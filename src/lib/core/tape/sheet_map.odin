package tape

import "base:runtime"

// Compact spreadsheet archive handle and packed OOXML coordinate map (`Sheet_Map`),
// stored on `Doc_Ext` for XLSX/XLSM surgical editing. Zero for other formats.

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
	Fill_Merged,
}

Sheet_Map_Flags :: bit_set[Sheet_Map_Flag; u8]

Sheet_Header :: struct {
	lo, n: u32,
}

// Explicit discriminants preserve the `.bstury` wire layout (`WIRE_VERSION :: 1`).
Sheet_Formula_Flag :: enum u8 {
	Shared_Master = 0,
	Array_Master  = 2,
	Array_Slave   = 3,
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
	if uint(ci) < uint(entry.col_n) {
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

// Places a `Sheet_Map`'s packed `meta` slice (and `archive` when `.Inline`) inside `base`, or only advances `size^` when `base == nil`.
@(private)
ext_sheet_lists :: proc "contextless" (size: ^int, base: [^]u8, sm: ^Sheet_Map) {
	if sm == nil {
		return
	}
	meta := ext_list(size, base, sm.meta)
	if base != nil {
		sm.meta = meta
	}
	if sm.archive_mode == .Inline {
		archive := ext_list(size, base, sm.archive)
		if base != nil {
			sm.archive = archive
		}
	}
}

@(private = "file")
sheet_map_words :: proc "contextless" (sheets_n, rows_n, cols_n, forms_n, merges_n, hdrs_n, bytes_n: u64) -> u64 {
	return u64(size_of(Sheet_Map_Header) / 4) +
		sheets_n * (size_of(Sheet_Map_Entry) / 4) +
		rows_n +
		cols_n +
		forms_n * (size_of(Sheet_Formula) / 4) +
		merges_n * (size_of(Sheet_Merge) / 4) +
		hdrs_n * (size_of(Sheet_Header) / 4) +
		(bytes_n + 3) / 4
}

@(private = "file")
pack_slice :: proc "contextless" (meta: []u32, pos: ^int, src: []$T) #no_bounds_check {
	if len(src) > 0 {
		dst := ([^]T)(raw_data(meta[pos^:]))[:len(src)]
		copy(dst, src)
		pos^ += int((u64(len(src)) * size_of(T) + 3) / 4)
	}
}

@(private = "file")
view_slice :: proc "contextless" ($T: typeid, meta: []u32, pos: ^int, n: u32) -> []T #no_bounds_check {
	if n == 0 {
		return nil
	}
	out := ([^]T)(raw_data(meta[pos^:]))[:n]
	pos^ += int((u64(n) * size_of(T) + 3) / 4)
	return out
}

// Packs `view` into a 4-byte-aligned `[]u32` metadata blob suitable for `Sheet_Map.meta`.
@(require_results)
sheet_map_pack :: proc(view: Sheet_Map_View, allocator: runtime.Allocator) -> (meta: []u32, err: runtime.Allocator_Error) {
	#assert(size_of(Sheet_Map_Header) % 4 == 0 && align_of(Sheet_Map_Header) == 4)
	#assert(size_of(Sheet_Map_Entry) % 4 == 0 && align_of(Sheet_Map_Entry) == 4)
	#assert(size_of(Sheet_Formula) % 4 == 0 && align_of(Sheet_Formula) == 4)
	#assert(size_of(Sheet_Merge) % 4 == 0 && align_of(Sheet_Merge) == 4)
	#assert(size_of(Sheet_Header) % 4 == 0 && align_of(Sheet_Header) == 4)

	if u64(len(view.sheets)) > u64(max(u32)) || u64(len(view.row_nums)) > u64(max(u32)) ||
	   u64(len(view.col_map)) > u64(max(u32)) || u64(len(view.formulas)) > u64(max(u32)) ||
	   u64(len(view.merges)) > u64(max(u32)) || u64(len(view.headers)) > u64(max(u32)) ||
	   u64(len(view.bytes)) > u64(max(u32)) {
		return nil, .Out_Of_Memory
	}
	total := sheet_map_words(
		u64(len(view.sheets)), u64(len(view.row_nums)), u64(len(view.col_map)),
		u64(len(view.formulas)), u64(len(view.merges)), u64(len(view.headers)), u64(len(view.bytes)),
	)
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
	pack_slice(meta, &pos, view.sheets)
	pack_slice(meta, &pos, view.row_nums)
	pack_slice(meta, &pos, view.col_map)
	pack_slice(meta, &pos, view.formulas)
	pack_slice(meta, &pos, view.merges)
	pack_slice(meta, &pos, view.headers)
	pack_slice(meta, &pos, view.bytes)
	return meta, nil
}

// Decodes zero-copy typed views out of `sm.meta`.
sheet_map_view :: proc "contextless" (sm: ^Sheet_Map) -> (v: Sheet_Map_View, ok: bool) {
	if sm == nil || len(sm.meta) < size_of(Sheet_Map_Header) / 4 {
		return {}, false
	}
	hdr := (^Sheet_Map_Header)(raw_data(sm.meta))^
	total := sheet_map_words(
		u64(hdr.sheets_n), u64(hdr.row_nums_n), u64(hdr.col_map_n),
		u64(hdr.formulas_n), u64(hdr.merges_n), u64(hdr.headers_n), u64(hdr.bytes_n),
	)
	if total > u64(len(sm.meta)) {
		return {}, false
	}
	pos := size_of(Sheet_Map_Header) / 4
	v.sheets = view_slice(Sheet_Map_Entry, sm.meta, &pos, hdr.sheets_n)
	v.row_nums = view_slice(u32, sm.meta, &pos, hdr.row_nums_n)
	v.col_map = view_slice(u32, sm.meta, &pos, hdr.col_map_n)
	v.formulas = view_slice(Sheet_Formula, sm.meta, &pos, hdr.formulas_n)
	v.merges = view_slice(Sheet_Merge, sm.meta, &pos, hdr.merges_n)
	v.headers = view_slice(Sheet_Header, sm.meta, &pos, hdr.headers_n)
	v.bytes = view_slice(u8, sm.meta, &pos, hdr.bytes_n)
	v.selector_lo = hdr.selector_lo
	v.selector_n = hdr.selector_n
	v.selector = hdr.selector
	v.header_row = hdr.header_row
	v.flags = hdr.flags
	return v, true
}
