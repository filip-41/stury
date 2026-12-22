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
	validate_only := false,
) -> (out: Decoded_Facts, err: Error) #no_bounds_check {
	if len(raw) < 12 {
		return {}, ierr(.Bad_Stream, "facts header truncated")
	}
	fcount := get_u32(raw, 0)
	slab_len := get_u64(raw, 4)
	if fcount != want_count {
		return {}, ierr(.Bad_Stream, "fact_count mismatch")
	}
	if fcount > lim.max_facts {
		return {}, limit_err(.Nodes, "fact_count")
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
	slab_ascii := true
	if len(slab) > 0 {
		valid, is_ascii := kernel.utf8_valid(slab)
		if !valid {
			return {}, ierr(.Bad_Utf8, "facts utf8")
		}
		slab_ascii = is_ascii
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

	facts: []tape.Fact
	wide_tags: [dynamic]spell.Number
	if !validate_only {
		raw_facts, ferr := tape.alloc_exact(int(fcount) * size_of(tape.Fact), align_of(tape.Fact), allocator)
		if ferr != nil {
			return {}, ierr(.Out_Of_Memory, "facts")
		}
		facts = ([^]tape.Fact)(raw_data(raw_facts))[:int(fcount)]
		wide_tags.allocator = allocator
	}
	defer if err.kind != .None && !validate_only {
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
			if !vok || name_n == 0 || name_n > u32(tape.ATTRIBUTE_NAME_MAX) || val_n_u > u64(max(u32)) || aflags & ~(ATTR_FLAG_BOOLEAN | tape.FACT_MARKS_FORMAT) != 0 {
				return {}, ierr(.Bad_Stream, "attr header fields")
			}
			val_n := u32(val_n_u)
			is_bool := aflags & ATTR_FLAG_BOOLEAN != 0
			attr_marks := transmute(tape.Fact_Marks)(aflags & tape.FACT_MARKS_FORMAT)
			if is_bool {
				if val_n != 0 || u64(name_n) > slab_len - slab_pos {
					return {}, ierr(.Bad_Stream, "bool attr bounds")
				}
				lo := slab_base_lo + slab_pos
				slab_pos += u64(name_n)
				if !slab_ascii && !utf8_boundary_ok(slab, slab_pos, slab_len) {
					return {}, ierr(.Bad_Utf8, "bool attr utf8 boundary")
				}
				if !validate_only {
					facts[i] = tape.Fact{lo = lo, node = node, n = name_n, spelling = u16(name_n), kind = .Attribute, marks = attr_marks}
				}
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
				if !validate_only {
					facts[i] = tape.Fact{lo = lo, node = node, n = u32(need), spelling = u16(name_n), kind = .Attribute, marks = attr_marks}
				}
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
			if !validate_only {
				at, marks := tape.tag_number_marks(num)
				if .Wide in marks {
					at = u32(len(wide_tags))
					if _, aerr := append(&wide_tags, num); aerr != nil {
						return {}, ierr(.Out_Of_Memory, "wide tag")
					}
				}
				facts[i] = tape.Fact{lo = 0, node = node, value_at = at, kind = .Tag_Number, marks = marks}
			}
		case .Namespace:
			if rlen - pos < 2 { return {}, ierr(.Bad_Stream, "namespace") }
			ns_val := get_u16(recs, pos); pos += 2
			if ns_val > u16(max(tape.Known_Namespace)) { return {}, ierr(.Bad_Data, "known namespace") }
			if !validate_only {
				facts[i] = tape.Fact{node = node, spelling = ns_val, kind = .Namespace}
			}
		case .Style:
			if pos >= rlen { return {}, ierr(.Bad_Stream, "style") }
			sv := recs[pos]; pos += 1
			if sv > u8(max(tape.Style)) { return {}, ierr(.Bad_Data, "style enum") }
			if !validate_only {
				facts[i] = tape.Fact{node = node, value_at = u32(sv), kind = .Style}
			}
		case .Template_Syntax:
			if pos >= rlen { return {}, ierr(.Bad_Stream, "template fact") }
			tv := recs[pos]; pos += 1
			if tv > 1 { return {}, ierr(.Bad_Data, "template flag") }
			if !validate_only {
				facts[i] = tape.Fact{node = node, value_at = u32(tv), kind = .Template_Syntax}
			}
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
			if !slab_ascii && !utf8_boundary_ok(slab, slab_pos, slab_len) {
				return {}, ierr(.Bad_Utf8, "fact utf8 boundary")
			}
			if !validate_only {
				facts[i] = tape.Fact{lo = lo, node = node, n = u32(slen_u), spelling = sp, kind = kind}
			}
		case:
			if !validate_only {
				facts[i] = tape.Fact{node = node, kind = kind}
			}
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
	depths, derr := make([]u32, int(count), allocator)
	if derr != nil {
		delete(scopes, allocator)
		return {}, ierr(.Out_Of_Memory, "markup scope depths")
	}
	defer delete(depths, allocator)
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
		d: u32
		if par == tape.NO_SCOPE {
			if lim.max_depth == 0 {
				return {}, limit_err(.Depth, "max_depth")
			}
			d = 1
		} else {
			if par >= u32(i) {
				return {}, ierr(.Bad_Data, "markup scope parent index")
			}
			ps := scopes[par]
			if u32(ps.node) >= nd || u32(ps.end) < end {
				return {}, ierr(.Bad_Data, "markup scope parent range")
			}
			if depths[par] >= lim.max_depth {
				return {}, limit_err(.Depth, "max_depth")
			}
			d = depths[par] + 1
		}
		depths[i] = d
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
	validate_only := false,
	borrow := false,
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

	#assert(int(max(tape.Sheet_Map_Flag)) == 7)
	if selector > u8(tape.Sheet_Selector.Defined_Name) {
		return {}, false, ierr(.Bad_Data, "sheet selector/flags")
	}
	if u64(archive_n) > lim.max_arena_bytes || u64(bytes_n) > lim.max_arena_bytes {
		return {}, false, limit_err(.Memory, "sheet bytes")
	}
	if sheets_n > lim.max_nodes || row_nums_n > lim.max_nodes || col_map_n > lim.max_nodes ||
	   formulas_n > lim.max_nodes || merges_n > lim.max_nodes || headers_n > lim.max_nodes {
		return {}, false, limit_err(.Nodes, "sheet counts")
	}
	want := u64(44) + u64(sheets_n) * 88 + u64(row_nums_n) * 4 + u64(col_map_n) * 4 +
		u64(formulas_n) * 12 + u64(merges_n) * 16 + u64(headers_n) * 8 + u64(bytes_n) + u64(archive_n)
	if want != u64(len(raw)) {
		return {}, false, ierr(.Bad_Stream, "sheet length")
	}
	if u64(sel_lo) > u64(bytes_n) || u64(sel_n) > u64(bytes_n) - u64(sel_lo) {
		return {}, false, ierr(.Bad_Data, "sheet selector range")
	}

	// Validate all entries in-place before allocating the single packed `[]u32`.
	pos := 44
	for _ in 0 ..< int(sheets_n) {
		if get_u16(raw, pos + 86) != 0 { return {}, false, ierr(.Bad_Data, "sheet entry reserved") }
		if u64(get_u32(raw, pos + 0)) + u64(get_u32(raw, pos + 4)) > u64(bytes_n) ||
		   u64(get_u32(raw, pos + 8)) + u64(get_u32(raw, pos + 12)) > u64(bytes_n) ||
		   u64(get_u32(raw, pos + 16)) + u64(get_u32(raw, pos + 20)) > u64(bytes_n) ||
		   u64(get_u32(raw, pos + 24)) + u64(get_u32(raw, pos + 28)) > u64(row_nums_n) ||
		   u64(get_u32(raw, pos + 32)) + u64(get_u32(raw, pos + 36)) > u64(col_map_n) ||
		   u64(get_u32(raw, pos + 40)) + u64(get_u32(raw, pos + 44)) > u64(formulas_n) ||
		   u64(get_u32(raw, pos + 48)) + u64(get_u32(raw, pos + 52)) > u64(merges_n) ||
		   u64(get_u32(raw, pos + 56)) + u64(get_u32(raw, pos + 60)) > u64(headers_n) {
			return {}, false, ierr(.Bad_Data, "sheet entry range")
		}
		pos += 88
	}
	rows_off := pos
	pos += int(row_nums_n) * 4
	cols_off := pos
	pos += int(col_map_n) * 4
	form_off := pos
	for _ in 0 ..< int(formulas_n) {
		if raw[pos + 8] & ~u8(0b1101) != 0 || raw[pos + 9] != 0 || get_u16(raw, pos + 10) != 0 {
			return {}, false, ierr(.Bad_Data, "sheet formula flags")
		}
		pos += 12
	}
	merge_off := pos
	pos += int(merges_n) * 16
	hdr_off := pos
	for _ in 0 ..< int(headers_n) {
		if u64(get_u32(raw, pos)) + u64(get_u32(raw, pos + 4)) > u64(bytes_n) {
			return {}, false, ierr(.Bad_Data, "sheet header span")
		}
		pos += 8
	}
	bytes_off := pos
	if bytes_n > 0 {
		if valid, _ := kernel.utf8_valid(raw[bytes_off : bytes_off + int(bytes_n)]); !valid {
			return {}, false, ierr(.Bad_Utf8, "sheet bytes utf8")
		}
	}
	if validate_only {
		return {}, archive_n > 0, {}
	}

	// D1: pack directly into a single `[]u32` allocation (eliminates 6 temp slices + double-copy).
	SHEET_ENTRY_U32 :: size_of(tape.Sheet_Map_Entry) / 4
	FORMULA_U32 :: size_of(tape.Sheet_Formula) / 4
	MERGE_U32 :: size_of(tape.Sheet_Merge) / 4
	HEADER_U32 :: size_of(tape.Sheet_Header) / 4
	SHEET_HDR_U32 :: 10
	bytes_words := (u64(bytes_n) + 3) / 4
	total_u64 := u64(SHEET_HDR_U32) + u64(sheets_n) * SHEET_ENTRY_U32 + u64(row_nums_n) + u64(col_map_n) +
		u64(formulas_n) * FORMULA_U32 + u64(merges_n) * MERGE_U32 + u64(headers_n) * HEADER_U32 + bytes_words
	if total_u64 > u64(max(int) / 4) {
		return {}, false, limit_err(.Memory, "sheet meta size")
	}
	packed, perr := make([]u32, int(total_u64), allocator)
	if perr != nil {
		return {}, false, ierr(.Out_Of_Memory, "sheet meta pack")
	}
	packed[0] = sheets_n
	packed[1] = row_nums_n
	packed[2] = col_map_n
	packed[3] = formulas_n
	packed[4] = merges_n
	packed[5] = headers_n
	packed[6] = bytes_n
	packed[7] = sel_lo
	packed[8] = sel_n
	packed[9] = u32(header_row) | (u32(selector) << 16) | (u32(flags) << 24)
	wp := SHEET_HDR_U32
	if sheets_n > 0 {
		out_s := ([^]tape.Sheet_Map_Entry)(raw_data(packed[wp:]))[:int(sheets_n)]
		rp := 44
		for i in 0 ..< int(sheets_n) {
			out_s[i] = {
				name_lo           = get_u32(raw, rp + 0),
				name_n            = get_u32(raw, rp + 4),
				target_lo         = get_u32(raw, rp + 8),
				target_n          = get_u32(raw, rp + 12),
				table_target_lo   = get_u32(raw, rp + 16),
				table_target_n    = get_u32(raw, rp + 20),
				row_lo            = get_u32(raw, rp + 24),
				row_n             = get_u32(raw, rp + 28),
				col_lo            = get_u32(raw, rp + 32),
				col_n             = get_u32(raw, rp + 36),
				formula_lo        = get_u32(raw, rp + 40),
				formula_n         = get_u32(raw, rp + 44),
				merge_lo          = get_u32(raw, rp + 48),
				merge_n           = get_u32(raw, rp + 52),
				header_lo         = get_u32(raw, rp + 56),
				header_n          = get_u32(raw, rp + 60),
				header_row_num    = get_u32(raw, rp + 64),
				col_offset        = get_u32(raw, rp + 68),
				col_limit         = get_u32(raw, rp + 72),
				row_lo_bound      = get_u32(raw, rp + 76),
				row_hi_bound      = get_u32(raw, rp + 80),
				table_totals_rows = get_u16(raw, rp + 84),
			}
			rp += 88
		}
		wp += int(sheets_n) * SHEET_ENTRY_U32
	}
	if row_nums_n > 0 {
		copy(([^]u8)(raw_data(packed[wp:]))[:int(row_nums_n) * 4], raw[rows_off : rows_off + int(row_nums_n) * 4])
		wp += int(row_nums_n)
	}
	if col_map_n > 0 {
		copy(([^]u8)(raw_data(packed[wp:]))[:int(col_map_n) * 4], raw[cols_off : cols_off + int(col_map_n) * 4])
		wp += int(col_map_n)
	}
	if formulas_n > 0 {
		out_f := ([^]tape.Sheet_Formula)(raw_data(packed[wp:]))[:int(formulas_n)]
		rp := form_off
		for i in 0 ..< int(formulas_n) {
			out_f[i] = {row_num = get_u32(raw, rp), col = get_u32(raw, rp + 4), flags = transmute(tape.Sheet_Formula_Flags)raw[rp + 8]}
			rp += 12
		}
		wp += int(formulas_n) * FORMULA_U32
	}
	if merges_n > 0 {
		copy(([^]u8)(raw_data(packed[wp:]))[:int(merges_n) * 16], raw[merge_off : merge_off + int(merges_n) * 16])
		wp += int(merges_n) * MERGE_U32
	}
	if headers_n > 0 {
		copy(([^]u8)(raw_data(packed[wp:]))[:int(headers_n) * 8], raw[hdr_off : hdr_off + int(headers_n) * 8])
		wp += int(headers_n) * HEADER_U32
	}
	if bytes_n > 0 {
		copy(([^]u8)(raw_data(packed[wp:]))[:int(bytes_n)], raw[bytes_off : bytes_off + int(bytes_n)])
	}

	arch_off := bytes_off + int(bytes_n)
	archive_slice: []u8
	archive_mode := tape.Sheet_Archive_Mode.Borrowed
	if archive_n > 0 {
		if borrow {
			archive_slice = raw[arch_off : arch_off + int(archive_n)]
		} else {
			ac, aerr := tape.alloc_exact(int(archive_n), 8, allocator)
			if aerr != nil {
				delete(packed, allocator)
				return {}, false, ierr(.Out_Of_Memory, "sheet archive")
			}
			copy(ac, raw[arch_off : arch_off + int(archive_n)])
			archive_slice = ac
			archive_mode = .Heap
		}
	}
	return tape.Sheet_Map {
		archive      = archive_slice,
		meta         = packed,
		archive_mode = archive_mode,
	}, len(archive_slice) > 0, {}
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
		dups    = tape.Duplicates(dups_b),
		options = unpack_dsv_flags(raw[1], raw[2], dsv_flags),
	}, {}
}
