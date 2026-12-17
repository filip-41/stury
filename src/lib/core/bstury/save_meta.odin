package bstury

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Metadata and extension stream encoders: `STREAM_FACTS`, `STREAM_MARKUP_NS`, `STREAM_SHEET`,
// and `STREAM_ORIGIN`.

@(private)
Facts_Output :: struct {
	payload:     [dynamic]u8,
	fact_count:  u32,
	arena_bytes: u64,
}

@(private)
facts_output_destroy :: proc(f: ^Facts_Output) {
	delete(f.payload)
	f^ = {}
}

// Appends UTF-8 sanitized bytes to `dst`: fast bulk copy when valid UTF-8, else replaces ill-formed
// byte sequences (from `tolerate = {.Invalid_Utf8}`) with U+FFFD so saved files always load cleanly.
@(private = "file")
append_utf8_clean :: proc(dst: ^[dynamic]u8, raw: []u8) -> (written: u64, ok: bool) {
	if len(raw) == 0 {
		return 0, true
	}
	if valid, _ := kernel.utf8_valid(raw); valid {
		if !append_slice(dst, raw) {
			return 0, false
		}
		return u64(len(raw)), true
	}
	start := len(dst^)
	i := 0
	for i < len(raw) {
		b := raw[i]
		if b < 0x80 {
			if !append_byte(dst, b) { return 0, false }
			i += 1
			continue
		}
		// Check maximal valid UTF-8 sequence at `i`; otherwise emit U+FFFD (EF BF BD).
		rem := len(raw) - i
		if b >= 0xC2 && b <= 0xDF && rem >= 2 && (raw[i + 1] & 0xC0) == 0x80 {
			if !append_slice(dst, raw[i : i + 2]) { return 0, false }
			i += 2
		} else if b >= 0xE0 && b <= 0xEF && rem >= 3 && (raw[i + 1] & 0xC0) == 0x80 && (raw[i + 2] & 0xC0) == 0x80 &&
			!(b == 0xE0 && raw[i + 1] < 0xA0) && !(b == 0xED && raw[i + 1] >= 0xA0) {
			if !append_slice(dst, raw[i : i + 3]) { return 0, false }
			i += 3
		} else if b >= 0xF0 && b <= 0xF4 && rem >= 4 && (raw[i + 1] & 0xC0) == 0x80 && (raw[i + 2] & 0xC0) == 0x80 && (raw[i + 3] & 0xC0) == 0x80 &&
			!(b == 0xF0 && raw[i + 1] < 0x90) && !(b == 0xF4 && raw[i + 1] >= 0x90) {
			if !append_slice(dst, raw[i : i + 4]) { return 0, false }
			i += 4
		} else {
			if !append_slice(dst, []u8{0xEF, 0xBF, 0xBD}) { return 0, false }
			i += 1
		}
	}
	return u64(len(dst^) - start), true
}

// Encodes all `doc.facts` (plus opt-in `.Styles` facts when `opts.preserve_styles` is true) into
// `STREAM_FACTS`. Attributes are stored directly as `name="val"` (or `name` for boolean attrs) in
// `slab` so `arena_bytes == len(slab)`, enabling zero-copy borrowing on load and single-memcpy in owned mode.
//
// Wire layout:
//   [fact_count:u32][slab_len:u64][records...][slab_utf8...]
@(private)
encode_facts_stream :: proc(
	doc: ^tape.Document,
	opts: Save_Options,
	node_remap: []u32,
	allocator: runtime.Allocator,
) -> (out: Facts_Output, err: Error) {
	want_spelled_styles := opts.preserve_styles && .Styles in doc.flags
	if len(doc.facts) == 0 && !want_spelled_styles {
		return {}, {}
	}

	records := make([dynamic]u8, 0, max(len(doc.facts) * 8, 64), allocator)
	slab := make([dynamic]u8, 0, max(len(doc.facts) * 16, 64), allocator)
	scratch := make([dynamic]u8, 0, 256, allocator)
	scratch2 := make([dynamic]u8, 0, 256, allocator)
	defer {
		delete(records)
		delete(slab)
		delete(scratch)
		delete(scratch2)
	}

	prev_node := u32(0)
	seen_no_node := false
	fact_count := u32(0)

	emit_node_ref :: proc(records: ^[dynamic]u8, prev: ^u32, seen_no: ^bool, node: tape.Node_Index, remap: []u32) -> (ok: bool, bad: bool) {
		if node == tape.NO_NODE {
			seen_no^ = true
			return append_uvarint(records, 0), false
		}
		if seen_no^ {
			return false, true
		}
		mapped := u32(node)
		if len(remap) > 0 {
			if int(node) >= len(remap) {
				return false, true
			}
			mapped = remap[int(node)]
		}
		if mapped < prev^ {
			return false, true
		}
		delta := u64(mapped - prev^) + 1
		prev^ = mapped
		return append_uvarint(records, delta), false
	}

	emit_style :: proc(records: ^[dynamic]u8, prev: ^u32, seen_no: ^bool, node: tape.Node_Index, st: tape.Style, remap: []u32) -> (ok: bool, bad: bool) {
		if !append_byte(records, u8(tape.Fact_Kind.Style)) { return false, false }
		ok_n, bad_n := emit_node_ref(records, prev, seen_no, node, remap)
		if !ok_n || bad_n { return ok_n, bad_n }
		return append_byte(records, u8(st)), false
	}

	emit_fact :: proc(
		doc: ^tape.Document,
		f: tape.Fact,
		records, slab, scratch, scratch2: ^[dynamic]u8,
		prev_node: ^u32,
		seen_no_node: ^bool,
		node_remap: []u32,
	) -> Error {
		if !append_byte(records, u8(f.kind)) {
			return ierr(.Out_Of_Memory, "fact kind")
		}
		ok_n, bad_n := emit_node_ref(records, prev_node, seen_no_node, f.node, node_remap)
		if bad_n { return ierr(.Bad_Data, "unsorted fact node") }
		if !ok_n { return ierr(.Out_Of_Memory, "fact node") }

		#partial switch f.kind {
		case .Attribute:
			nk, nv := tape.attribute(doc, f)
			name_b, nok, noom := decode_scalar(doc, nk, scratch)
			if noom { return ierr(.Out_Of_Memory, "attr name") }
			if !nok || len(name_b) == 0 { return ierr(.Bad_Data, "attr name") }
			if len(name_b) > int(tape.ATTRIBUTE_NAME_MAX) {
				return ierr(.Bad_Data, "attr name too long")
			}
			// Detect boolean HTML attribute (no `=` in raw span).
			raw_span := tape.span_bytes(doc, f.lo, f.n)
			is_bool := false
			p := min(int(f.spelling), len(raw_span))
			for p < len(raw_span) && (raw_span[p] == ' ' || raw_span[p] == '\t' || raw_span[p] == '\n' || raw_span[p] == '\r') {
				p += 1
			}
			if p >= len(raw_span) || (raw_span[p] != '=' && !(len(raw_span) - p > 1 && (raw_span[len(raw_span) - 1] == '"' || raw_span[len(raw_span) - 1] == '\''))) {
				is_bool = true
			}
			val_b: []u8
			if !is_bool {
				vb, vok, voom := decode_scalar(doc, nv, scratch2)
				if voom { return ierr(.Out_Of_Memory, "attr val") }
				if !vok { return ierr(.Bad_Data, "attr val") }
				val_b = vb
			}
			aflags := ATTR_FLAG_BOOLEAN if is_bool else u8(0)
			if is_bool {
				wn, wok := append_utf8_clean(slab, name_b)
				if !wok || wn == 0 || wn > u64(tape.ATTRIBUTE_NAME_MAX) { return ierr(.Out_Of_Memory, "attr slab") }
				if !append_byte(records, aflags) || !append_u16(records, u16(wn)) || !append_uvarint(records, 0) {
					return ierr(.Out_Of_Memory, "attr meta")
				}
			} else {
				wn, wok := append_utf8_clean(slab, name_b)
				if !wok || wn == 0 || wn > u64(tape.ATTRIBUTE_NAME_MAX) { return ierr(.Out_Of_Memory, "attr slab") }
				if !append_slice(slab, []u8{'=', '"'}) { return ierr(.Out_Of_Memory, "attr eq") }
				wv, vok2 := append_utf8_clean(slab, val_b)
				if !vok2 || !append_byte(slab, '"') { return ierr(.Out_Of_Memory, "attr val slab") }
				if !append_byte(records, aflags) || !append_u16(records, u16(wn)) || !append_uvarint(records, wv) {
					return ierr(.Out_Of_Memory, "attr meta")
				}
			}
		case .Tag_Number:
			num, ok := tape.fact_number(doc, f)
			if !ok {
				return ierr(.Bad_Data, "tag number")
			}
			switch num.kind {
			case .Int:
				v := i64(num.bits)
				if v >= i64(min(i32)) && v <= i64(max(i32)) {
					if !append_byte(records, 0) || !append_u32(records, u32(i32(v))) { return ierr(.Out_Of_Memory, "tag i32") }
				} else {
					if !append_byte(records, 1) || !append_u64(records, num.bits) { return ierr(.Out_Of_Memory, "tag i64") }
				}
			case .Uint:
				if !append_byte(records, 2) || !append_u64(records, num.bits) { return ierr(.Out_Of_Memory, "tag u64") }
			case .Float:
				if !append_byte(records, 3) || !append_u64(records, num.bits) { return ierr(.Out_Of_Memory, "tag f64") }
			case .Wide:
				return ierr(.Bad_Data, "wide tag number")
			}
		case .Namespace:
			if !append_u16(records, f.spelling) { return ierr(.Out_Of_Memory, "namespace") }
		case .Style:
			if !append_byte(records, u8(f.value_at)) { return ierr(.Out_Of_Memory, "style") }
		case .Template_Syntax:
			if !append_byte(records, 1 if f.value_at != 0 else 0) { return ierr(.Out_Of_Memory, "template fact") }
		case .Comment, .Comment_Inline, .Comment_Foot, .Tag, .Anchor, .Alias,
		     .Instruction, .Instruction_Foot, .Doctype, .Directive, .Formula, .Merge, .Link:
			raw := tape.span_bytes(doc, f.lo, f.n)
			wlen, wok := append_utf8_clean(slab, raw)
			if !wok { return ierr(.Out_Of_Memory, "fact span") }
			if !append_u16(records, f.spelling) || !append_uvarint(records, wlen) {
				return ierr(.Out_Of_Memory, "fact span meta")
			}
		case:
			// Diagnostic kinds with no span/payload encode 0 extra bytes.
		}
		return {}
	}

	if !want_spelled_styles {
		for f in doc.facts {
			err = emit_fact(doc, f, &records, &slab, &scratch, &scratch2, &prev_node, &seen_no_node, node_remap)
			if err.kind != .None { return {}, err }
			fact_count += 1
		}
	} else {
		// Merge-walk `doc.nodes` (spelled styles) and `doc.facts` in ascending `node` order without
		// emitting a duplicate `.Style` fact if a node already carries one.
		fi := 0
		for ni in 0 ..< len(doc.nodes) {
			idx := tape.Node_Index(ni)
			for fi < len(doc.facts) && doc.facts[fi].node < idx {
				err = emit_fact(doc, doc.facts[fi], &records, &slab, &scratch, &scratch2, &prev_node, &seen_no_node, node_remap)
				if err.kind != .None { return {}, err }
				fact_count += 1
				fi += 1
			}
			has_style_fact := false
			for fi < len(doc.facts) && doc.facts[fi].node == idx {
				if doc.facts[fi].kind == .Style {
					has_style_fact = true
				}
				err = emit_fact(doc, doc.facts[fi], &records, &slab, &scratch, &scratch2, &prev_node, &seen_no_node, node_remap)
				if err.kind != .None { return {}, err }
				fact_count += 1
				fi += 1
			}
			if !has_style_fact {
				tok := doc.nodes[ni]
				is_dated := .Dates in doc.flags && tok.kind == .String && tok.spelling & tape.TEXT_STYLE == tape.STYLE_DATED
				st := tape.style(doc, idx) if !is_dated else tape.Style.None
				if st != .None && st != .Plain {
					ok_s, bad_s := emit_style(&records, &prev_node, &seen_no_node, idx, st, node_remap)
					if bad_s { return {}, ierr(.Bad_Data, "spelled style order") }
					if !ok_s { return {}, ierr(.Out_Of_Memory, "spelled style") }
					fact_count += 1
				}
			}
		}
		for fi < len(doc.facts) {
			err = emit_fact(doc, doc.facts[fi], &records, &slab, &scratch, &scratch2, &prev_node, &seen_no_node, node_remap)
			if err.kind != .None { return {}, err }
			fact_count += 1
			fi += 1
		}
	}

	if fact_count == 0 {
		return {}, {}
	}

	total := 12 + len(records) + len(slab)
	payload := make([dynamic]u8, 0, total, allocator)
	if !append_u32(&payload, fact_count) ||
	   !append_u64(&payload, u64(len(slab))) ||
	   !append_slice(&payload, records[:]) ||
	   !append_slice(&payload, slab[:]) {
		delete(payload)
		return {}, ierr(.Out_Of_Memory, "facts payload")
	}
	return Facts_Output {
		payload     = payload,
		fact_count  = fact_count,
		arena_bytes = u64(len(slab)),
	}, {}
}

// Encodes `Markup_Ext.scopes` into `STREAM_MARKUP_NS`.
// Layout: [flags:u8 (bit0=whole)][scope_count:u32]{ [node:u32][end:u32][parent:u32] }*
@(private)
encode_markup_ns_stream :: proc(m: ^tape.Markup_Ext, allocator: runtime.Allocator) -> (buf: [dynamic]u8, err: Error) {
	if m == nil || (len(m.scopes) == 0 && !m.whole) {
		return nil, {}
	}
	buf = make([dynamic]u8, 0, 5 + len(m.scopes) * 12, allocator)
	flags := u8(1) if m.whole else u8(0)
	if !append_byte(&buf, flags) || !append_u32(&buf, u32(len(m.scopes))) {
		delete(buf)
		return nil, ierr(.Out_Of_Memory, "markup ns")
	}
	for sc in m.scopes {
		if !append_u32(&buf, u32(sc.node)) || !append_u32(&buf, u32(sc.end)) || !append_u32(&buf, sc.parent) {
			delete(buf)
			return nil, ierr(.Out_Of_Memory, "markup ns entry")
		}
	}
	return buf, {}
}

// Encodes `Sheet_Map` (packed metadata + optional ZIP archive when `include_archive` is true).
@(private)
encode_sheet_stream :: proc(sm: tape.Sheet_Map, include_archive: bool, allocator: runtime.Allocator) -> (buf: [dynamic]u8, has_archive: bool, err: Error) {
	archive := sm.archive if include_archive else nil
	if len(sm.meta) == 0 && len(archive) == 0 {
		return nil, false, {}
	}
	if u64(len(archive)) > u64(max(u32)) {
		return nil, false, ierr(.Limit, "sheet archive exceeds 4 GiB")
	}
	view: tape.Sheet_Map_View
	if len(sm.meta) > 0 {
		sm_copy := sm
		ok: bool
		view, ok = tape.sheet_map_view(&sm_copy)
		if !ok {
			return nil, false, ierr(.Bad_Data, "sheet map view")
		}
	}
	est_sz := 44 +
		len(view.sheets) * 88 +
		len(view.row_nums) * 4 +
		len(view.col_map) * 4 +
		len(view.formulas) * 12 +
		len(view.merges) * 16 +
		len(view.headers) * 8 +
		len(view.bytes) +
		len(archive)
	buf = make([dynamic]u8, 0, est_sz, allocator)
	if !append_u32(&buf, u32(len(archive))) ||
	   !append_u32(&buf, u32(len(view.sheets))) ||
	   !append_u32(&buf, u32(len(view.row_nums))) ||
	   !append_u32(&buf, u32(len(view.col_map))) ||
	   !append_u32(&buf, u32(len(view.formulas))) ||
	   !append_u32(&buf, u32(len(view.merges))) ||
	   !append_u32(&buf, u32(len(view.headers))) ||
	   !append_u32(&buf, u32(len(view.bytes))) ||
	   !append_u32(&buf, view.selector_lo) ||
	   !append_u32(&buf, view.selector_n) ||
	   !append_u16(&buf, view.header_row) ||
	   !append_byte(&buf, u8(view.selector)) ||
	   !append_byte(&buf, transmute(u8)view.flags) {
		delete(buf)
		return nil, false, ierr(.Out_Of_Memory, "sheet header")
	}
	for e in view.sheets {
		if !append_u32(&buf, e.name_lo) || !append_u32(&buf, e.name_n) ||
		   !append_u32(&buf, e.target_lo) || !append_u32(&buf, e.target_n) ||
		   !append_u32(&buf, e.table_target_lo) || !append_u32(&buf, e.table_target_n) ||
		   !append_u32(&buf, e.row_lo) || !append_u32(&buf, e.row_n) ||
		   !append_u32(&buf, e.col_lo) || !append_u32(&buf, e.col_n) ||
		   !append_u32(&buf, e.formula_lo) || !append_u32(&buf, e.formula_n) ||
		   !append_u32(&buf, e.merge_lo) || !append_u32(&buf, e.merge_n) ||
		   !append_u32(&buf, e.header_lo) || !append_u32(&buf, e.header_n) ||
		   !append_u32(&buf, e.header_row_num) || !append_u32(&buf, e.col_offset) ||
		   !append_u32(&buf, e.col_limit) || !append_u32(&buf, e.row_lo_bound) ||
		   !append_u32(&buf, e.row_hi_bound) || !append_u16(&buf, e.table_totals_rows) ||
		   !append_u16(&buf, 0) {
			delete(buf)
			return nil, false, ierr(.Out_Of_Memory, "sheet entry")
		}
	}
	when ODIN_ENDIAN == .Little {
		if len(view.row_nums) > 0 {
			if !append_slice(&buf, ([^]u8)(raw_data(view.row_nums))[:len(view.row_nums) * 4]) {
				delete(buf); return nil, false, ierr(.Out_Of_Memory, "sheet rows")
			}
		}
		if len(view.col_map) > 0 {
			if !append_slice(&buf, ([^]u8)(raw_data(view.col_map))[:len(view.col_map) * 4]) {
				delete(buf); return nil, false, ierr(.Out_Of_Memory, "sheet cols")
			}
		}
	} else {
		for v in view.row_nums { if !append_u32(&buf, v) { delete(buf); return nil, false, ierr(.Out_Of_Memory, "sheet rows") } }
		for v in view.col_map  { if !append_u32(&buf, v) { delete(buf); return nil, false, ierr(.Out_Of_Memory, "sheet cols") } }
	}
	for f in view.formulas {
		if !append_u32(&buf, f.row_num) || !append_u32(&buf, f.col) || !append_byte(&buf, transmute(u8)f.flags) ||
		   !append_byte(&buf, 0) || !append_u16(&buf, 0) {
			delete(buf); return nil, false, ierr(.Out_Of_Memory, "sheet formulas")
		}
	}
	for m in view.merges {
		if !append_u32(&buf, m.row_lo) || !append_u32(&buf, m.row_hi) || !append_u32(&buf, m.col_lo) || !append_u32(&buf, m.col_hi) {
			delete(buf); return nil, false, ierr(.Out_Of_Memory, "sheet merges")
		}
	}
	for h in view.headers {
		if !append_u32(&buf, h.lo) || !append_u32(&buf, h.n) {
			delete(buf); return nil, false, ierr(.Out_Of_Memory, "sheet headers")
		}
	}
	if !append_slice(&buf, view.bytes) || !append_slice(&buf, archive) {
		delete(buf)
		return nil, false, ierr(.Out_Of_Memory, "sheet blobs")
	}
	return buf, len(archive) > 0, {}
}

// Encodes non-zero `tape.Origin` into a 24-byte `STREAM_ORIGIN` payload.
@(private)
encode_origin_stream :: proc(origin: tape.Origin, allocator: runtime.Allocator) -> (buf: [dynamic]u8, err: Error) {
	if origin.byte == 0 && origin.line == 0 && origin.col == 0 {
		return nil, {}
	}
	buf = make([dynamic]u8, 0, 24, allocator)
	if !append_u64(&buf, origin.byte) || !append_u64(&buf, origin.line) || !append_u64(&buf, origin.col) {
		delete(buf)
		return nil, ierr(.Out_Of_Memory, "origin")
	}
	return buf, {}
}

// Encodes 8-byte `STREAM_TABULAR_META` (`dups` + `Dsv_Options`) for tree-encoded tabular docs (ragged/no_header).
@(private)
encode_tabular_meta_stream :: proc(te: ^tape.Tabular_Ext, allocator: runtime.Allocator) -> (buf: [dynamic]u8, err: Error) {
	if te == nil {
		return nil, {}
	}
	dsv_flags := u8(0)
	if te.options.no_header { dsv_flags |= 1 << 0 }
	if te.options.infer     { dsv_flags |= 1 << 1 }
	if te.options.crlf      { dsv_flags |= 1 << 2 }
	buf = make([dynamic]u8, 0, 8, allocator)
	if !append_byte(&buf, u8(te.dups)) ||
	   !append_byte(&buf, te.options.delimiter) ||
	   !append_byte(&buf, te.options.comment) ||
	   !append_byte(&buf, dsv_flags) ||
	   !append_u32(&buf, 0) {
		delete(buf)
		return nil, ierr(.Out_Of_Memory, "tabular meta")
	}
	return buf, {}
}
