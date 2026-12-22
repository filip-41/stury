package bstury

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Metadata and extension stream encoders: `STREAM_FACTS`, `STREAM_MARKUP_NS`, `STREAM_SHEET`,
// and `STREAM_ORIGIN`.

@(private)
Facts_Output :: struct {
	payload:     [dynamic]u8,
	fact_count:  u32,
	arena_bytes: u64,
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
	p := raw_data(raw)
	end := p[len(raw):]
	for i < len(raw) {
		b := raw[i]
		if b < 0x80 {
			if !append_byte(dst, b) { return 0, false }
			i += 1
			continue
		}
		buf: [4]u8
		n, q := spell.utf8_lax(p[i:], end, &buf[0])
		if !append_slice(dst, buf[:n]) { return 0, false }
		i = int(uintptr(q) - uintptr(p))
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

	records, rerr := make([dynamic]u8, 0, max(len(doc.facts) * 8, 64), allocator)
	slab, serr := make([dynamic]u8, 0, max(len(doc.facts) * 16, 64), allocator)
	scratch, sc1err := make([dynamic]u8, 0, 256, allocator)
	scratch2, sc2err := make([dynamic]u8, 0, 256, allocator)
	defer {
		delete(records)
		delete(slab)
		delete(scratch)
		delete(scratch2)
	}
	if rerr != nil || serr != nil || sc1err != nil || sc2err != nil {
		return {}, ierr(.Out_Of_Memory, "facts buffers")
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
			nk, nv, has_val := tape.attribute_parts(doc, f)
			name_b, nok, noom := decode_scalar(doc, nk, scratch)
			if noom { return ierr(.Out_Of_Memory, "attr name") }
			if !nok || len(name_b) == 0 { return ierr(.Bad_Data, "attr name") }
			if len(name_b) > int(tape.ATTRIBUTE_NAME_MAX) {
				return ierr(.Bad_Data, "attr name too long")
			}
			is_bool := !has_val
			val_b: []u8
			if !is_bool {
				vb, vok, voom := decode_scalar(doc, nv, scratch2)
				if voom { return ierr(.Out_Of_Memory, "attr val") }
				if !vok { return ierr(.Bad_Data, "attr val") }
				val_b = vb
			}
			fmt_marks := transmute(u8)f.marks & tape.FACT_MARKS_FORMAT
			aflags := (ATTR_FLAG_BOOLEAN if is_bool else u8(0)) | fmt_marks
			wn, wok := append_utf8_clean(slab, name_b)
			if !wok { return ierr(.Out_Of_Memory, "attr slab") }
			if wn == 0 || wn > u64(tape.ATTRIBUTE_NAME_MAX) { return ierr(.Bad_Data, "attr name too long") }
			wv := u64(0)
			if !is_bool {
				if !append_slice(slab, []u8{'=', '"'}) { return ierr(.Out_Of_Memory, "attr eq") }
				vok2: bool
				wv, vok2 = append_utf8_clean(slab, val_b)
				if !vok2 || !append_byte(slab, '"') { return ierr(.Out_Of_Memory, "attr val slab") }
				if wv > u64(max(u32)) || wn + wv + 3 > u64(max(u32)) { return limit_err(.Memory, "attr val exceeds u32") }
			}
			if !append_byte(records, aflags) || !append_u16(records, u16(wn)) || !append_uvarint(records, wv) {
				return ierr(.Out_Of_Memory, "attr meta")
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
			if f.value_at > u32(max(tape.Style)) { return ierr(.Bad_Data, "style enum") }
			if !append_byte(records, u8(f.value_at)) { return ierr(.Out_Of_Memory, "style") }
		case .Template_Syntax:
			if !append_byte(records, 1 if f.value_at != 0 else 0) { return ierr(.Out_Of_Memory, "template fact") }
		case .Comment, .Comment_Inline, .Comment_Foot, .Tag, .Anchor, .Alias,
		     .Instruction, .Instruction_Foot, .Doctype, .Directive, .Formula, .Merge, .Link:
			raw := tape.span_bytes(doc, f.lo, f.n)
			wlen, wok := append_utf8_clean(slab, raw)
			if !wok { return ierr(.Out_Of_Memory, "fact span") }
			if wlen > u64(max(u32)) { return limit_err(.Memory, "fact span exceeds u32") }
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

	total := u64(12) + u64(len(records)) + u64(len(slab))
	if total > u64(max(int)) {
		return {}, limit_err(.Memory, "facts payload exceeds int")
	}
	payload, perr := make([dynamic]u8, 0, int(total), allocator)
	if perr != nil {
		return {}, ierr(.Out_Of_Memory, "facts payload")
	}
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
	if u64(len(m.scopes)) > u64(max(u32)) || u64(5) + u64(len(m.scopes)) * 12 > u64(max(int)) {
		return nil, limit_err(.Memory, "markup ns exceeds int")
	}
	mbuf, merr := make([dynamic]u8, 0, 5 + len(m.scopes) * 12, allocator)
	if merr != nil {
		return nil, ierr(.Out_Of_Memory, "markup ns")
	}
	buf = mbuf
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
	if u64(len(view.sheets)) > u64(max(u32)) || u64(len(view.row_nums)) > u64(max(u32)) ||
	   u64(len(view.col_map)) > u64(max(u32)) || u64(len(view.formulas)) > u64(max(u32)) ||
	   u64(len(view.merges)) > u64(max(u32)) || u64(len(view.headers)) > u64(max(u32)) ||
	   u64(len(view.bytes)) > u64(max(u32)) {
		return nil, false, limit_err(.Nodes, "sheet counts exceed u32")
	}
	est_u64 := u64(44) +
		u64(len(view.sheets)) * 88 +
		u64(len(view.row_nums)) * 4 +
		u64(len(view.col_map)) * 4 +
		u64(len(view.formulas)) * 12 +
		u64(len(view.merges)) * 16 +
		u64(len(view.headers)) * 8 +
		u64(len(view.bytes)) +
		u64(len(archive))
	if est_u64 > u64(max(int)) {
		return nil, false, limit_err(.Memory, "sheet stream exceeds int")
	}
	sbuf, serr := make([dynamic]u8, 0, int(est_u64), allocator)
	if serr != nil {
		return nil, false, ierr(.Out_Of_Memory, "sheet header")
	}
	buf = sbuf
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

// Encodes non-zero `tape.Origin` into `dst` (24-byte `STREAM_ORIGIN` payload).
@(private)
encode_origin_stream :: proc "contextless" (origin: tape.Origin, dst: ^[24]u8) -> bool {
	if origin.byte == 0 && origin.line == 0 && origin.col == 0 {
		return false
	}
	put_u64(dst[:], 0, origin.byte)
	put_u64(dst[:], 8, origin.line)
	put_u64(dst[:], 16, origin.col)
	return true
}

// Encodes 8-byte `STREAM_TABULAR_META` (`dups` + `Dsv_Options`) into `dst` for tree-encoded tabular docs.
@(private)
encode_tabular_meta_stream :: proc "contextless" (te: ^tape.Tabular_Ext, dst: ^[8]u8) -> bool {
	if te == nil {
		return false
	}
	dst[0] = u8(te.dups)
	dst[1] = te.options.delimiter
	dst[2] = te.options.comment
	dst[3] = pack_dsv_flags(te.options)
	put_u32(dst[:], 4, 0)
	return true
}
