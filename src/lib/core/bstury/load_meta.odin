package bstury

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Metadata and extension stream decoders: `STREAM_FACTS`, `STREAM_MARKUP_NS`, `STREAM_SHEET`,
// and `STREAM_ORIGIN`. Every stream enforces `Load_Limits`, wire-size lower bounds before allocating,
// ordering/nesting invariants, and clean rollback on error.

@(private)
Decoded_Facts :: struct {
	facts:       []tape.Fact,
	tag_numbers: []spell.Number,
	present:     tape.Facts,
	src_end:     u64,
}

@(private)
decode_facts_stream :: proc(
	raw: []u8,
	want_count: u32,
	node_count: u32,
	doc_src: []u8,
	src_start: u64,
	borrow: bool,
	stream_file_off: u64,
	lim: Load_Limits,
	allocator: runtime.Allocator,
) -> (out: Decoded_Facts, err: Error) #no_bounds_check {
	if len(raw) < 12 {
		return {}, ierr(.Bad_Stream, "facts header truncated")
	}
	fcount := get_u32(raw, 0)
	slab_len := get_u64(raw, 4)
	if fcount != want_count || fcount > lim.max_facts {
		return {}, ierr(.Limit, "fact_count")
	}
	if slab_len > u64(len(raw) - 12) {
		return {}, ierr(.Bad_Stream, "facts slab len")
	}
	rec_end := len(raw) - int(slab_len)
	recs := raw[12:rec_end]
	slab := raw[rec_end:]
	// Every fact record consumes at least 2 bytes (kind + node varint); check before allocating.
	if u64(fcount) * 2 > u64(len(recs)) {
		return {}, ierr(.Bad_Stream, "facts count exceeds record bytes")
	}
	if len(slab) > 0 {
		if valid, _ := kernel.utf8_valid(slab); !valid {
			return {}, ierr(.Bad_Utf8, "facts utf8")
		}
	}

	slab_base_lo: u64
	if borrow {
		slab_base_lo = stream_file_off + u64(rec_end)
	} else {
		if src_start > u64(len(doc_src)) || slab_len > u64(len(doc_src)) - src_start {
			return {}, ierr(.Bad_Stream, "facts arena overflow")
		}
		if len(slab) > 0 {
			copy(doc_src[int(src_start):], slab)
		}
		slab_base_lo = src_start
	}

	raw_facts, ferr := tape.alloc_exact(int(fcount) * size_of(tape.Fact), align_of(tape.Fact), allocator)
	if ferr != nil {
		return {}, ierr(.Out_Of_Memory, "facts")
	}
	facts := ([^]tape.Fact)(raw_data(raw_facts))[:int(fcount)]
	wide_tags: [dynamic]spell.Number
	wide_tags.allocator = allocator
	defer if err.kind != .None {
		delete(facts, allocator)
		delete(wide_tags)
	}

	pos := 0
	rlen := len(recs)
	slab_pos := u64(0)
	prev_node := u64(0)
	seen_no_node := false
	present := tape.Facts{}

	for i in 0 ..< int(fcount) {
		if pos >= rlen {
			return {}, ierr(.Bad_Stream, "facts records truncated")
		}
		kb := recs[pos]
		pos += 1
		if kb > u8(max(tape.Fact_Kind)) {
			return {}, ierr(.Bad_Data, "fact kind")
		}
		kind := tape.Fact_Kind(kb)
		nref, nok := read_uvarint(recs, &pos)
		if !nok {
			return {}, ierr(.Bad_Stream, "fact node ref")
		}
		node: tape.Node_Index
		if nref == 0 {
			seen_no_node = true
			node = tape.NO_NODE
		} else {
			if seen_no_node {
				return {}, ierr(.Bad_Data, "fact node after NO_NODE")
			}
			delta := nref - 1
			if delta > u64(node_count) || prev_node + delta >= u64(node_count) {
				return {}, ierr(.Bad_Data, "fact node out of range")
			}
			prev_node += delta
			node = tape.Node_Index(prev_node)
		}
		present += {kind}

		#partial switch kind {
		case .Attribute:
			if rlen - pos < 3 { return {}, ierr(.Bad_Stream, "attr header") }
			aflags := recs[pos]
			name_n := u32(get_u16(recs, pos + 1))
			pos += 3
			val_n_u, vok := read_uvarint(recs, &pos)
			if !vok || name_n == 0 || name_n > u32(tape.ATTRIBUTE_NAME_MAX) || val_n_u > u64(max(u32)) || aflags & ~ATTR_FLAG_BOOLEAN != 0 {
				return {}, ierr(.Bad_Stream, "attr header fields")
			}
			val_n := u32(val_n_u)
			is_bool := aflags & ATTR_FLAG_BOOLEAN != 0
			if is_bool {
				if val_n != 0 || u64(name_n) > slab_len - slab_pos {
					return {}, ierr(.Bad_Stream, "bool attr bounds")
				}
				lo := slab_base_lo + slab_pos
				slab_pos += u64(name_n)
				facts[i] = tape.Fact{lo = lo, node = node, n = name_n, spelling = u16(name_n), kind = .Attribute}
			} else {
				need := u64(name_n) + u64(val_n) + 3
				if need > u64(max(u32)) || need > slab_len - slab_pos {
					return {}, ierr(.Bad_Stream, "attr slab bounds")
				}
				// Verify exact `name="val"` delimiters inside slab so `tape.attribute` invariants hold.
				if slab[int(slab_pos) + int(name_n)] != '=' ||
				   slab[int(slab_pos) + int(name_n) + 1] != '"' ||
				   slab[int(slab_pos + need) - 1] != '"' {
					return {}, ierr(.Bad_Data, "attr delimiter")
				}
				lo := slab_base_lo + slab_pos
				slab_pos += need
				facts[i] = tape.Fact{lo = lo, node = node, n = u32(need), spelling = u16(name_n), kind = .Attribute}
			}
		case .Tag_Number:
			if pos >= rlen { return {}, ierr(.Bad_Stream, "tag number tag") }
			ntag := recs[pos]; pos += 1
			num: spell.Number
			switch ntag {
			case 0:
				if rlen - pos < 4 { return {}, ierr(.Bad_Stream, "tag i32") }
				num = {bits = u64(i64(i32(get_u32(recs, pos)))), kind = .Int}
				pos += 4
			case 1:
				if rlen - pos < 8 { return {}, ierr(.Bad_Stream, "tag i64") }
				num = {bits = get_u64(recs, pos), kind = .Int}
				pos += 8
			case 2:
				if rlen - pos < 8 { return {}, ierr(.Bad_Stream, "tag u64") }
				num = {bits = get_u64(recs, pos), kind = .Uint}
				pos += 8
			case 3:
				if rlen - pos < 8 { return {}, ierr(.Bad_Stream, "tag f64") }
				num = {bits = get_u64(recs, pos), kind = .Float}
				pos += 8
			case:
				return {}, ierr(.Bad_Data, "tag number tag")
			}
			at, marks := tape.tag_number_marks(num)
			if .Wide in marks {
				at = u32(len(wide_tags))
				if _, aerr := append(&wide_tags, num); aerr != nil {
					return {}, ierr(.Out_Of_Memory, "wide tag")
				}
			}
			facts[i] = tape.Fact{lo = 0, node = node, value_at = at, kind = .Tag_Number, marks = marks}
		case .Namespace:
			if rlen - pos < 2 { return {}, ierr(.Bad_Stream, "namespace") }
			ns_val := get_u16(recs, pos); pos += 2
			if ns_val > u16(max(tape.Known_Namespace)) { return {}, ierr(.Bad_Data, "known namespace") }
			facts[i] = tape.Fact{node = node, spelling = ns_val, kind = .Namespace}
		case .Style:
			if pos >= rlen { return {}, ierr(.Bad_Stream, "style") }
			sv := recs[pos]; pos += 1
			if sv > u8(max(tape.Style)) { return {}, ierr(.Bad_Data, "style enum") }
			facts[i] = tape.Fact{node = node, value_at = u32(sv), kind = .Style}
		case .Template_Syntax:
			if pos >= rlen { return {}, ierr(.Bad_Stream, "template fact") }
			tv := recs[pos]; pos += 1
			if tv > 1 { return {}, ierr(.Bad_Data, "template flag") }
			facts[i] = tape.Fact{node = node, value_at = u32(tv), kind = .Template_Syntax}
		case .Comment, .Comment_Inline, .Comment_Foot, .Tag, .Anchor, .Alias,
		     .Instruction, .Instruction_Foot, .Doctype, .Directive, .Formula, .Merge, .Link:
			if rlen - pos < 2 { return {}, ierr(.Bad_Stream, "fact spelling") }
			sp := get_u16(recs, pos); pos += 2
			slen_u, sok := read_uvarint(recs, &pos)
			if !sok || slen_u > u64(max(u32)) || slen_u > slab_len - slab_pos {
				return {}, ierr(.Bad_Stream, "fact span bounds")
			}
			if u64(tape.fact_lead(sp)) + u64(tape.fact_tail(sp)) > slen_u {
				return {}, ierr(.Bad_Data, "fact lead/tail exceeds span")
			}
			lo := slab_base_lo + slab_pos
			slab_pos += slen_u
			facts[i] = tape.Fact{lo = lo, node = node, n = u32(slen_u), spelling = sp, kind = kind}
		case:
			facts[i] = tape.Fact{node = node, kind = kind}
		}
	}

	if pos != rlen || slab_pos != slab_len {
		return {}, ierr(.Bad_Stream, "facts trailing data")
	}

	tags_out: []spell.Number
	if len(wide_tags) > 0 {
		tags_out = wide_tags[:]
	} else {
		delete(wide_tags)
	}
	return Decoded_Facts {
		facts       = facts,
		tag_numbers = tags_out,
		present     = present,
		src_end     = src_start if borrow else src_start + slab_len,
	}, {}
}

// Decodes `STREAM_MARKUP_NS` into `tape.Markup_Ext`, enforcing strictly ascending `node` order and
// enclosing parent scopes required by `tape.namespace`'s binary search.
@(private)
decode_markup_ns_stream :: proc(
	raw: []u8,
	node_count: u32,
	lim: Load_Limits,
	allocator: runtime.Allocator,
) -> (m: tape.Markup_Ext, err: Error) #no_bounds_check {
	if len(raw) < 5 {
		return {}, ierr(.Bad_Stream, "markup ns truncated")
	}
	flags := raw[0]
	if flags & ~u8(1) != 0 {
		return {}, ierr(.Bad_Stream, "markup ns flags")
	}
	count := get_u32(raw, 1)
	if count > lim.max_nodes || u64(count) * 12 != u64(len(raw) - 5) {
		return {}, ierr(.Bad_Stream, "markup ns size")
	}
	m.whole = flags & 1 != 0
	if count == 0 {
		return m, {}
	}
	scopes, serr := make([]tape.Markup_Scope, int(count), allocator)
	if serr != nil {
		return {}, ierr(.Out_Of_Memory, "markup scopes")
	}
	defer if err.kind != .None {
		delete(scopes, allocator)
	}
	pos := 5
	for i in 0 ..< int(count) {
		nd := get_u32(raw, pos)
		end := get_u32(raw, pos + 4)
		par := get_u32(raw, pos + 8)
		pos += 12
		if nd >= node_count || end <= nd || end > node_count {
			return {}, ierr(.Bad_Data, "markup scope bounds")
		}
		if i > 0 && nd <= u32(scopes[i - 1].node) {
			return {}, ierr(.Bad_Data, "markup scope order")
		}
		if par != tape.NO_SCOPE {
			if par >= u32(i) {
				return {}, ierr(.Bad_Data, "markup scope parent index")
			}
			ps := scopes[par]
			if u32(ps.node) >= nd || u32(ps.end) < end {
				return {}, ierr(.Bad_Data, "markup scope parent range")
			}
		}
		scopes[i] = {node = tape.Node_Index(nd), end = tape.Node_Index(end), parent = par}
	}
	m.scopes = scopes
	return m, {}
}

// Decodes `STREAM_SHEET` into a packed `tape.Sheet_Map`.
@(private)
decode_sheet_stream :: proc(
	raw: []u8,
	lim: Load_Limits,
	allocator: runtime.Allocator,
) -> (sm: tape.Sheet_Map, has_archive: bool, err: Error) #no_bounds_check {
	if len(raw) < 44 {
		return {}, false, ierr(.Bad_Stream, "sheet truncated")
	}
	archive_n := get_u32(raw, 0)
	sheets_n := get_u32(raw, 4)
	row_nums_n := get_u32(raw, 8)
	col_map_n := get_u32(raw, 12)
	formulas_n := get_u32(raw, 16)
	merges_n := get_u32(raw, 20)
	headers_n := get_u32(raw, 24)
	bytes_n := get_u32(raw, 28)
	sel_lo := get_u32(raw, 32)
	sel_n := get_u32(raw, 36)
	header_row := get_u16(raw, 40)
	selector := raw[42]
	flags := raw[43]

	if selector > u8(tape.Sheet_Selector.Defined_Name) || flags & ~u8((1 << 7) - 1) != 0 {
		return {}, false, ierr(.Bad_Data, "sheet selector/flags")
	}
	if u64(archive_n) > lim.max_arena_bytes || u64(bytes_n) > lim.max_arena_bytes ||
	   sheets_n > lim.max_nodes || row_nums_n > lim.max_nodes || col_map_n > lim.max_nodes ||
	   formulas_n > lim.max_nodes || merges_n > lim.max_nodes || headers_n > lim.max_nodes {
		return {}, false, ierr(.Limit, "sheet counts")
	}
	want := u64(44) + u64(sheets_n) * 88 + u64(row_nums_n) * 4 + u64(col_map_n) * 4 +
		u64(formulas_n) * 12 + u64(merges_n) * 16 + u64(headers_n) * 8 + u64(bytes_n) + u64(archive_n)
	if want != u64(len(raw)) {
		return {}, false, ierr(.Bad_Stream, "sheet length")
	}
	if u64(sel_lo) > u64(bytes_n) || u64(sel_n) > u64(bytes_n) - u64(sel_lo) {
		return {}, false, ierr(.Bad_Data, "sheet selector range")
	}

	view: tape.Sheet_Map_View
	view.selector_lo = sel_lo
	view.selector_n = sel_n
	view.header_row = header_row
	view.selector = tape.Sheet_Selector(selector)
	view.flags = transmute(tape.Sheet_Map_Flags)flags
	defer {
		if len(view.sheets) > 0   { delete(view.sheets, allocator) }
		if len(view.row_nums) > 0 { delete(view.row_nums, allocator) }
		if len(view.col_map) > 0  { delete(view.col_map, allocator) }
		if len(view.formulas) > 0 { delete(view.formulas, allocator) }
		if len(view.merges) > 0   { delete(view.merges, allocator) }
		if len(view.headers) > 0  { delete(view.headers, allocator) }
	}

	pos := 44
	if sheets_n > 0 {
		s, aerr := make([]tape.Sheet_Map_Entry, int(sheets_n), allocator)
		if aerr != nil { return {}, false, ierr(.Out_Of_Memory, "sheet entries") }
		view.sheets = s
		for i in 0 ..< int(sheets_n) {
			if get_u16(raw, pos + 86) != 0 { return {}, false, ierr(.Bad_Data, "sheet entry reserved") }
			e := tape.Sheet_Map_Entry {
				name_lo           = get_u32(raw, pos + 0),
				name_n            = get_u32(raw, pos + 4),
				target_lo         = get_u32(raw, pos + 8),
				target_n          = get_u32(raw, pos + 12),
				table_target_lo   = get_u32(raw, pos + 16),
				table_target_n    = get_u32(raw, pos + 20),
				row_lo            = get_u32(raw, pos + 24),
				row_n             = get_u32(raw, pos + 28),
				col_lo            = get_u32(raw, pos + 32),
				col_n             = get_u32(raw, pos + 36),
				formula_lo        = get_u32(raw, pos + 40),
				formula_n         = get_u32(raw, pos + 44),
				merge_lo          = get_u32(raw, pos + 48),
				merge_n           = get_u32(raw, pos + 52),
				header_lo         = get_u32(raw, pos + 56),
				header_n          = get_u32(raw, pos + 60),
				header_row_num    = get_u32(raw, pos + 64),
				col_offset        = get_u32(raw, pos + 68),
				col_limit         = get_u32(raw, pos + 72),
				row_lo_bound      = get_u32(raw, pos + 76),
				row_hi_bound      = get_u32(raw, pos + 80),
				table_totals_rows = get_u16(raw, pos + 84),
			}
			pos += 88
			if u64(e.name_lo) + u64(e.name_n) > u64(bytes_n) ||
			   u64(e.target_lo) + u64(e.target_n) > u64(bytes_n) ||
			   u64(e.table_target_lo) + u64(e.table_target_n) > u64(bytes_n) ||
			   u64(e.row_lo) + u64(e.row_n) > u64(row_nums_n) ||
			   u64(e.col_lo) + u64(e.col_n) > u64(col_map_n) ||
			   u64(e.formula_lo) + u64(e.formula_n) > u64(formulas_n) ||
			   u64(e.merge_lo) + u64(e.merge_n) > u64(merges_n) ||
			   u64(e.header_lo) + u64(e.header_n) > u64(headers_n) {
				return {}, false, ierr(.Bad_Data, "sheet entry range")
			}
			view.sheets[i] = e
		}
	}
	if row_nums_n > 0 {
		rn, aerr := make([]u32, int(row_nums_n), allocator)
		if aerr != nil { return {}, false, ierr(.Out_Of_Memory, "sheet rows") }
		view.row_nums = rn
		for i in 0 ..< int(row_nums_n) { view.row_nums[i] = get_u32(raw, pos); pos += 4 }
	}
	if col_map_n > 0 {
		cm, aerr := make([]u32, int(col_map_n), allocator)
		if aerr != nil { return {}, false, ierr(.Out_Of_Memory, "sheet cols") }
		view.col_map = cm
		for i in 0 ..< int(col_map_n) { view.col_map[i] = get_u32(raw, pos); pos += 4 }
	}
	if formulas_n > 0 {
		fm, aerr := make([]tape.Sheet_Formula, int(formulas_n), allocator)
		if aerr != nil { return {}, false, ierr(.Out_Of_Memory, "sheet formulas") }
		view.formulas = fm
		for i in 0 ..< int(formulas_n) {
			fb := raw[pos + 8]
			if fb & ~u8((1 << 4) - 1) != 0 || raw[pos + 9] != 0 || get_u16(raw, pos + 10) != 0 {
				return {}, false, ierr(.Bad_Data, "sheet formula flags")
			}
			view.formulas[i] = {row_num = get_u32(raw, pos), col = get_u32(raw, pos + 4), flags = transmute(tape.Sheet_Formula_Flags)fb}
			pos += 12
		}
	}
	if merges_n > 0 {
		mg, aerr := make([]tape.Sheet_Merge, int(merges_n), allocator)
		if aerr != nil { return {}, false, ierr(.Out_Of_Memory, "sheet merges") }
		view.merges = mg
		for i in 0 ..< int(merges_n) {
			view.merges[i] = {row_lo = get_u32(raw, pos), row_hi = get_u32(raw, pos + 4), col_lo = get_u32(raw, pos + 8), col_hi = get_u32(raw, pos + 12)}
			pos += 16
		}
	}
	if headers_n > 0 {
		hd, aerr := make([]tape.Sheet_Header, int(headers_n), allocator)
		if aerr != nil { return {}, false, ierr(.Out_Of_Memory, "sheet headers") }
		view.headers = hd
		for i in 0 ..< int(headers_n) {
			h := tape.Sheet_Header{lo = get_u32(raw, pos), n = get_u32(raw, pos + 4)}
			if u64(h.lo) + u64(h.n) > u64(bytes_n) { return {}, false, ierr(.Bad_Data, "sheet header span") }
			view.headers[i] = h
			pos += 8
		}
	}
	view.bytes = raw[pos : pos + int(bytes_n)]
	pos += int(bytes_n)

	packed, perr := tape.sheet_map_pack(view, allocator)
	if perr != nil {
		return {}, false, ierr(.Out_Of_Memory, "sheet meta pack")
	}
	archive_copy: []u8
	if archive_n > 0 {
		ac, aerr := tape.alloc_exact(int(archive_n), 8, allocator)
		if aerr != nil {
			delete(packed, allocator)
			return {}, false, ierr(.Out_Of_Memory, "sheet archive")
		}
		copy(ac, raw[pos : pos + int(archive_n)])
		archive_copy = ac
	}
	return tape.Sheet_Map {
		archive      = archive_copy,
		meta         = packed,
		archive_mode = .Heap if len(archive_copy) > 0 else .Borrowed,
	}, len(archive_copy) > 0, {}
}

// Decodes 24-byte `STREAM_ORIGIN`.
@(private)
decode_origin_stream :: proc "contextless" (raw: []u8) -> (o: tape.Origin, err: Error) #no_bounds_check {
	if len(raw) != 24 {
		return {}, ierr(.Bad_Stream, "origin size")
	}
	return tape.Origin {
		byte = get_u64(raw, 0),
		line = get_u64(raw, 8),
		col  = get_u64(raw, 16),
	}, {}
}

// Decodes 8-byte `STREAM_TABULAR_META` (`dups` + `Dsv_Options`) for tree-encoded tabular docs.
@(private)
decode_tabular_meta_stream :: proc "contextless" (raw: []u8) -> (ext: tape.Tabular_Ext, err: Error) #no_bounds_check {
	if len(raw) != 8 {
		return {}, ierr(.Bad_Stream, "tabular meta size")
	}
	dups_b := raw[0]
	dsv_flags := raw[3]
	if dups_b > u8(tape.Duplicates.Group) || dsv_flags & ~u8(0x07) != 0 || get_u32(raw, 4) != 0 {
		return {}, ierr(.Bad_Stream, "tabular meta header")
	}
	return tape.Tabular_Ext {
		dups = tape.Duplicates(dups_b),
		options = tape.Dsv_Options {
			delimiter = raw[1],
			comment   = raw[2],
			no_header = dsv_flags & (1 << 0) != 0,
			infer     = dsv_flags & (1 << 1) != 0,
			crlf      = dsv_flags & (1 << 2) != 0,
		},
	}, {}
}
