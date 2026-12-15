package sheet

import "base:runtime"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/ops/edit"

// Surgical byte-splice patcher for OpenDocument Spreadsheet (`content.xml`).
// Splits `table:number-rows-repeated` and `table:number-columns-repeated` spans in place without
// expanding untouched repeated blanks, preserves `table:style-name`, merge spans, and untouched
// `<office:annotation>` nodes, strips `calcext:value-type` on value rewrites, supports full
// insert/update/delete for `.@formula` (splicing `xmlns:of` onto `<office:document-content>`
// when absent) and `.@comment` (`<office:annotation>`, preserving `<dc:creator>`/`<dc:date>`).

@(private)
ODS_OF_NS_DECL :: ` xmlns:of="urn:oasis:names:tc:opendocument:xmlns:of:1.2"`

@(private = "file")
Ods_Row_Span :: struct {
	row_start:    u64,
	row_end:      u64, // inclusive
	open_lo:      int,
	open_hi:      int,
	close_hi:     int,
	self_closing: bool,
	hidden:       bool,
	has_data:     bool,
	has_rep_attr: bool,
	rep_attr_lo:  int, // includes leading whitespace
	rep_attr_hi:  int,
	rep_attr_nm:  string,
}

@(private = "file")
Ods_Cell_Span :: struct {
	col_start:    u64,
	col_end:      u64, // inclusive
	open_lo:      int,
	open_hi:      int,
	close_hi:     int,
	self_closing: bool,
	is_covered:   bool,
	has_rep_attr: bool,
	rep_attr_lo:  int, // includes leading whitespace
	rep_attr_hi:  int,
	rep_attr_nm:  string,
}

@(private = "file")
Ods_Table_Scan :: struct {
	plan_idx:        int,
	table_open_lo:   int,
	table_open_hi:   int,
	table_close_lo:  int,
	table_self:      bool,
	insert_rows_off: int,
	next_row_num:    u64,
	rows:            [dynamic]Ods_Row_Span,
}

@(private = "file")
is_ods_value_attr_local :: #force_inline proc "contextless" (loc: string) -> bool {
	switch loc {
	case "value-type", "value", "boolean-value", "date-value", "time-value", "string-value", "currency":
		return true
	}
	return false
}

// Emits `elem_bytes` with its repeat attribute adjusted to `new_rep` (or stripped when `new_rep == 1`).
@(private = "file", require_results, optimization_mode = "favor_size")
ods_emit_with_repeat :: proc(
	dst: ^[dynamic]u8,
	elem_bytes: []u8,
	elem_base: int,
	open_hi: int,
	self_closing: bool,
	has_rep: bool,
	rep_lo: int,
	rep_hi: int,
	rep_name: string,
	new_rep: u64,
) -> runtime.Allocator_Error {
	if new_rep == 1 {
		if !has_rep {
			append(dst, ..elem_bytes) or_return
			return nil
		}
		rel_lo := rep_lo - elem_base
		rel_hi := rep_hi - elem_base
		append(dst, ..elem_bytes[:rel_lo]) or_return
		append(dst, ..elem_bytes[rel_hi:]) or_return
		return nil
	}
	nbuf: [32]u8
	nk := spell.put_u64(raw_data(nbuf[:]), new_rep)
	if has_rep {
		rel_lo := rep_lo - elem_base
		rel_hi := rep_hi - elem_base
		append(dst, ..elem_bytes[:rel_lo]) or_return
		append(dst, ' ') or_return
		append(dst, ..transmute([]u8)rep_name) or_return
		append(dst, ..transmute([]u8)string(`="`)) or_return
		append(dst, ..nbuf[:nk]) or_return
		append(dst, '"') or_return
		append(dst, ..elem_bytes[rel_hi:]) or_return
		return nil
	}
	ins := (open_hi - elem_base) - (2 if self_closing else 1)
	append(dst, ..elem_bytes[:ins]) or_return
	append(dst, ' ') or_return
	append(dst, ..transmute([]u8)rep_name) or_return
	append(dst, ..transmute([]u8)string(`="`)) or_return
	append(dst, ..nbuf[:nk]) or_return
	append(dst, '"') or_return
	append(dst, ..elem_bytes[ins:]) or_return
	return nil
}

@(private, require_results, optimization_mode = "favor_size")
ods_append_p_lines :: proc(dst: ^[dynamic]u8, text: string) -> runtime.Allocator_Error {
	rem := text
	for {
		nl := -1
		for i in 0 ..< len(rem) {
			if rem[i] == '\n' {
				nl = i
				break
			}
		}
		line := rem[:nl] if nl >= 0 else rem
		append(dst, ..transmute([]u8)string(`<text:p>`)) or_return
		ods_append_text_line(dst, line) or_return
		append(dst, ..transmute([]u8)string(`</text:p>`)) or_return
		if nl < 0 {
			break
		}
		rem = rem[nl + 1:]
	}
	return nil
}

// Rewrites an existing `<office:annotation>...</office:annotation>` preserving its opening tag
// and non-`<text:p>`/`<text:h>` direct children (`<dc:creator>`, `<dc:date>`, etc.).
@(private = "file", require_results, optimization_mode = "favor_size")
ods_rewrite_annotation :: proc(
	dst: ^[dynamic]u8,
	annot_bytes: []u8,
	new_text: string,
	allocator: runtime.Allocator,
) -> edit.Error {
	if len(annot_bytes) == 0 {
		append(dst, ..transmute([]u8)string(`<office:annotation>`)) or_return
		ods_append_p_lines(dst, new_text) or_return
		append(dst, ..transmute([]u8)string(`</office:annotation>`)) or_return
		return nil
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, annot_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return edit.refuse(.Invalid_Result, "malformed ODS annotation XML")
	}
	defer xml_reader_destroy(&xr)
	body := xr.src

	open_hi := 0
	self_closing := false
	child_depth := 0
	in_child := false
	child_is_p := false
	child_lo := 0
	close_lo := len(body)

	// Record non-paragraph child spans (e.g. `<dc:creator>`, `<dc:date>`).
	Span :: struct { lo, hi: int }
	kept_meta := make([dynamic]Span, allocator)
	defer delete(kept_meta)

	saw_root := false
	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return edit.refuse(.Invalid_Result, "malformed ODS annotation XML")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			if !saw_root {
				saw_root = true
				open_hi = tok.hi
				self_closing = tok.self_closing
				continue
			}
			if !in_child {
				loc := xml_tok_local(tok)
				is_p := loc == "p" || loc == "h"
				if tok.self_closing {
					if !is_p {
						append(&kept_meta, Span{lo = tok.lo, hi = tok.hi}) or_return
					}
				} else {
					in_child = true
					child_depth = xr.depth
					child_is_p = is_p
					child_lo = tok.lo
				}
			}
		case .End_Elem:
			if in_child && xr.depth < child_depth {
				if !child_is_p {
					append(&kept_meta, Span{lo = child_lo, hi = tok.hi}) or_return
				}
				in_child = false
			} else if saw_root && xr.depth == 0 {
				close_lo = tok.lo
			}
		}
	}

	if !saw_root {
		append(dst, ..transmute([]u8)string(`<office:annotation>`)) or_return
		ods_append_p_lines(dst, new_text) or_return
		append(dst, ..transmute([]u8)string(`</office:annotation>`)) or_return
		return nil
	}

	if self_closing {
		append(dst, ..body[:open_hi - 2]) or_return
		append(dst, '>') or_return
	} else {
		append(dst, ..body[:open_hi]) or_return
	}
	for sp in kept_meta {
		append(dst, ..body[sp.lo:sp.hi]) or_return
	}
	ods_append_p_lines(dst, new_text) or_return
	if self_closing {
		append(dst, ..transmute([]u8)string(`</office:annotation>`)) or_return
	} else {
		append(dst, ..body[close_lo:]) or_return
	}
	return nil
}

// Formats a patched `<table:table-cell ...>...</table:table-cell>` (or fresh cell when `existing_xml` is empty).
@(private = "file", require_results, optimization_mode = "favor_size")
ods_format_patched_cell :: proc(
	dst: ^[dynamic]u8,
	existing_xml: []u8,
	ce: Cell_Patch,
	allocator: runtime.Allocator,
) -> edit.Error {
	clear(dst)

	strip_val_attrs := ce.val_edited || ce.formula_kind == .Set
	strip_formula_attr := ce.formula_kind == .Set || ce.formula_kind == .Delete || ce.val_edited
	keep_old_p := !ce.val_edited && ce.formula_kind != .Set

	kept_attrs := make([dynamic]u8, allocator)
	defer delete(kept_attrs)
	Span :: struct { lo, hi: int }
	old_p_spans := make([dynamic]Span, allocator)
	defer delete(old_p_spans)
	other_spans := make([dynamic]Span, allocator)
	defer delete(other_spans)
	has_annot := false
	annot_span := Span{}

	existing_body: []u8
	if len(existing_xml) > 0 {
		xr: Xml_Reader
		if rerr := xml_reader_init(&xr, existing_xml, 64, true, nil, 0, allocator); rerr != nil {
			return edit.refuse(.Invalid_Result, "malformed ODS table-cell XML")
		}
		defer xml_reader_destroy(&xr)
		existing_body = xr.src

		saw_cell := false
		cell_depth := 0
		in_child := false
		child_depth := 0
		child_lo := 0
		child_kind := u8(0) // 0=other, 1=p/h, 2=annotation

		for {
			tok, terr := xml_next(&xr)
			if terr != nil {
				return edit.refuse(.Invalid_Result, "malformed ODS table-cell XML")
			}
			if tok.kind == .Eof {
				break
			}
			#partial switch tok.kind {
			case .Start_Elem:
				if !saw_cell {
					saw_cell = true
					cell_depth = xr.depth
					for a in xml_attrs(&xr) {
						loc := xml_attr_local(a)
						if loc == "number-columns-repeated" {
							continue
						}
						if strip_val_attrs && is_ods_value_attr_local(loc) {
							continue
						}
						if strip_formula_attr && loc == "formula" {
							continue
						}
						append(&kept_attrs, ' ') or_return
						append(&kept_attrs, ..existing_body[a.lo:a.hi]) or_return
					}
					continue
				}
				if !in_child {
					cur_d := xr.depth + (1 if tok.self_closing else 0)
					if cur_d == cell_depth + 1 {
						loc := xml_tok_local(tok)
						ck := u8(0)
						if loc == "p" || loc == "h" {
							ck = 1
						} else if loc == "annotation" {
							ck = 2
						}
						if tok.self_closing {
							if ck == 1 {
								append(&old_p_spans, Span{lo = tok.lo, hi = tok.hi}) or_return
							} else if ck == 2 {
								if !has_annot {
									has_annot = true
									annot_span = {lo = tok.lo, hi = tok.hi}
								}
							} else {
								append(&other_spans, Span{lo = tok.lo, hi = tok.hi}) or_return
							}
						} else {
							in_child = true
							child_depth = xr.depth
							child_lo = tok.lo
							child_kind = ck
						}
					}
				}
			case .End_Elem:
				if in_child && xr.depth < child_depth {
					sp := Span{lo = child_lo, hi = tok.hi}
					if child_kind == 1 {
						append(&old_p_spans, sp) or_return
					} else if child_kind == 2 {
						if !has_annot {
							has_annot = true
							annot_span = sp
						}
					} else {
						append(&other_spans, sp) or_return
					}
					in_child = false
				}
			}
		}
	}

	// Build opening tag `<table:table-cell ...>`.
	append(dst, ..transmute([]u8)string(`<table:table-cell`)) or_return
	append(dst, ..kept_attrs[:]) or_return

	if ce.formula_kind == .Set {
		append(dst, ..transmute([]u8)string(` table:formula="of:=`)) or_return
		xml_append_attr_escaped(dst, ce.formula_text) or_return
		append(dst, '"') or_return
	}

	// Prepare new value attrs & display body when `ce.val_edited`.
	body_buf := make([dynamic]u8, allocator)
	defer delete(body_buf)

	// 1. Annotation child (always placed first inside `<table:table-cell>` per ODF 1.2 §9.1.4).
	switch ce.comment_kind {
	case .Keep:
		if has_annot {
			append(&body_buf, ..existing_body[annot_span.lo:annot_span.hi]) or_return
		}
	case .Delete:
		// Omit annotation.
	case .Set:
		old_ab := existing_body[annot_span.lo:annot_span.hi] if has_annot else nil
		ods_rewrite_annotation(&body_buf, old_ab, ce.comment_text, allocator) or_return
	}

	// 2. Value attributes and `<text:p>` display content.
	if ce.val_edited {
		val := ce.val
		switch val.kind {
		case .Clear:
			// No value attrs, no `<text:p>`.
		case .Int:
			nbuf: [32]u8
			nk := spell.put_i64(raw_data(nbuf[:]), val.i)
			append(dst, ..transmute([]u8)string(` office:value-type="float" office:value="`)) or_return
			append(dst, ..nbuf[:nk]) or_return
			append(dst, '"') or_return
			append(&body_buf, ..transmute([]u8)string(`<text:p>`)) or_return
			append(&body_buf, ..nbuf[:nk]) or_return
			append(&body_buf, ..transmute([]u8)string(`</text:p>`)) or_return
		case .Float:
			nbuf: [48]u8
			ns, nok := format_f64_for_xlsx(val.f, &nbuf)
			if !nok {
				return edit.refuse(.Unspellable_Value, "non-finite float cannot be written to ODS")
			}
			append(dst, ..transmute([]u8)string(` office:value-type="float" office:value="`)) or_return
			append(dst, ..transmute([]u8)ns) or_return
			append(dst, '"') or_return
			append(&body_buf, ..transmute([]u8)string(`<text:p>`)) or_return
			append(&body_buf, ..transmute([]u8)ns) or_return
			append(&body_buf, ..transmute([]u8)string(`</text:p>`)) or_return
		case .Bool:
			append(dst, ..transmute([]u8)string(` office:value-type="boolean" office:boolean-value="`)) or_return
			append(dst, ..transmute([]u8)(string("true") if val.b else string("false"))) or_return
			append(dst, '"') or_return
			append(&body_buf, ..transmute([]u8)(string(`<text:p>TRUE</text:p>`) if val.b else string(`<text:p>FALSE</text:p>`))) or_return
		case .String:
			append(dst, ..transmute([]u8)string(` office:value-type="string"`)) or_return
			if ce.formula_kind == .Set {
				append(dst, ..transmute([]u8)string(` office:string-value="`)) or_return
				xml_append_attr_escaped(dst, val.s) or_return
				append(dst, '"') or_return
			}
			ods_append_p_lines(&body_buf, val.s) or_return
		case .Date:
			wrote_typed := false
			#partial switch val.date_kind {
			case .Local_Date:
				if _, _, _, dok := parse_iso_date_parts(val.s); dok && len(val.s) == 10 {
					append(dst, ..transmute([]u8)string(` office:value-type="date" office:date-value="`)) or_return
					xml_append_escaped(dst, val.s) or_return
					append(dst, '"') or_return
					ods_append_p_lines(&body_buf, val.s) or_return
					wrote_typed = true
				}
			case .Local_Datetime, .Datetime:
				dbuf: [64]u8
				if dv, dok := ods_date_value_from_iso(val.s, val.date_kind, &dbuf); dok {
					append(dst, ..transmute([]u8)string(` office:value-type="date" office:date-value="`)) or_return
					xml_append_escaped(dst, dv) or_return
					append(dst, '"') or_return
					ods_append_p_lines(&body_buf, val.s) or_return
					wrote_typed = true
				}
			case .Local_Time:
				tbuf: [32]u8
				if tv, tok := ods_time_value_from_iso(val.s, &tbuf); tok {
					append(dst, ..transmute([]u8)string(` office:value-type="time" office:time-value="`)) or_return
					xml_append_escaped(dst, tv) or_return
					append(dst, '"') or_return
					ods_append_p_lines(&body_buf, val.s) or_return
					wrote_typed = true
				}
			}
			if !wrote_typed {
				append(dst, ..transmute([]u8)string(` office:value-type="string"`)) or_return
				ods_append_p_lines(&body_buf, val.s) or_return
			}
		}
	} else if keep_old_p {
		for sp in old_p_spans {
			append(&body_buf, ..existing_body[sp.lo:sp.hi]) or_return
		}
	}

	// 3. Any other preserved child elements (e.g. `<draw:frame>`).
	for sp in other_spans {
		append(&body_buf, ..existing_body[sp.lo:sp.hi]) or_return
	}

	if len(body_buf) == 0 {
		append(dst, ..transmute([]u8)string(`/>`)) or_return
	} else {
		append(dst, '>') or_return
		append(dst, ..body_buf[:]) or_return
		append(dst, ..transmute([]u8)string(`</table:table-cell>`)) or_return
	}
	return nil
}

// Formats a brand-new `<table:table-row>...</table:table-row>` for `cells` (sorted ascending by col).
@(private, require_results, optimization_mode = "favor_size")
ods_format_new_row :: proc(
	dst: ^[dynamic]u8,
	cells: []Cell_Patch,
	allocator: runtime.Allocator,
) -> edit.Error {
	append(dst, ..transmute([]u8)string(`<table:table-row>`)) or_return
	cell_xml := make([dynamic]u8, allocator)
	defer delete(cell_xml)

	col_cursor := u64(0)
	for ce in cells {
		if ce.val.kind == .Clear && ce.formula_kind != .Set && ce.comment_kind != .Set {
			continue
		}
		target_col := u64(ce.col)
		if target_col > col_cursor {
			gap := target_col - col_cursor
			if gap == 1 {
				append(dst, ..transmute([]u8)string(`<table:table-cell/>`)) or_return
			} else {
				nbuf: [32]u8
				nk := spell.put_u64(raw_data(nbuf[:]), gap)
				append(dst, ..transmute([]u8)string(`<table:table-cell table:number-columns-repeated="`)) or_return
				append(dst, ..nbuf[:nk]) or_return
				append(dst, ..transmute([]u8)string(`"/>`)) or_return
			}
		}
		ods_format_patched_cell(&cell_xml, nil, ce, allocator) or_return
		append(dst, ..cell_xml[:]) or_return
		col_cursor = target_col + 1
	}
	append(dst, ..transmute([]u8)string(`</table:table-row>`)) or_return
	return nil
}

// Surgically patches one unrepeated `<table:table-row>...</table:table-row>` XML slice with `edits`
// (sorted ascending by `col`), splitting `table:number-columns-repeated` spans in place and refusing
// edits targeting `<table:covered-table-cell>`.
@(private = "file", require_results, optimization_mode = "favor_size")
ods_patch_single_row :: proc(
	dst: ^[dynamic]u8,
	row_xml: []u8,
	edits: []Cell_Patch,
	allocator: runtime.Allocator,
) -> edit.Error {
	if len(edits) == 0 {
		append(dst, ..row_xml) or_return
		return nil
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, row_xml, 64, true, nil, 0, allocator); rerr != nil {
		return edit.refuse(.Invalid_Result, "malformed ODS table-row XML")
	}
	defer xml_reader_destroy(&xr)
	body := xr.src
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)

	cells := make([dynamic]Ods_Cell_Span, allocator)
	defer delete(cells)

	row_open_hi := 0
	row_self_closing := false
	row_close_lo := len(body)
	saw_row := false
	row_depth := 0
	in_cell := false
	cell_depth := 0
	cur_cell_idx := -1
	col_cursor := u64(0)

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return edit.refuse(.Invalid_Result, "malformed ODS table-row XML")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			if !saw_row {
				saw_row = true
				row_depth = xr.depth
				row_open_hi = tok.hi
				row_self_closing = tok.self_closing
				continue
			}
			if !in_cell {
				cur_d := xr.depth + (1 if tok.self_closing else 0)
				if cur_d == row_depth + 1 {
					loc := xml_tok_local(tok)
					is_cov := loc == "covered-table-cell"
					if loc == "table-cell" || is_cov {
						rep := u64(1)
						has_rep := false
						rep_lo, rep_hi := 0, 0
						rep_nm := "table:number-columns-repeated"
						for a in xml_attrs(&xr) {
							if xml_attr_local(a) == "number-columns-repeated" {
								rv, rverr := xml_attr_value(a, &scratch)
								if rverr != nil {
									return edit.refuse(.Invalid_Result, "malformed ODS column repeat attribute")
								}
								parsed, pok := parse_uint_range(rv, 1, max(u64))
								if !pok {
									return edit.refuse(.Invalid_Result, "invalid ODS column repeat count")
								}
								rep = parsed
								has_rep = true
								rep_lo = a.lo
								for rep_lo > tok.lo && (body[rep_lo - 1] == ' ' || body[rep_lo - 1] == '\t') {
									rep_lo -= 1
								}
								rep_hi = a.hi
								rep_nm = a.name
								break
							}
						}
						col_start := col_cursor
						col_end := max(u64) if rep - 1 > max(u64) - col_start else col_start + rep - 1
						col_cursor = max(u64) if rep > max(u64) - col_cursor else col_cursor + rep

						append(&cells, Ods_Cell_Span{
							col_start    = col_start,
							col_end      = col_end,
							open_lo      = tok.lo,
							open_hi      = tok.hi,
							close_hi     = tok.hi,
							self_closing = tok.self_closing,
							is_covered   = is_cov,
							has_rep_attr = has_rep,
							rep_attr_lo  = rep_lo,
							rep_attr_hi  = rep_hi,
							rep_attr_nm  = rep_nm,
						}) or_return
						if !tok.self_closing {
							in_cell = true
							cell_depth = xr.depth
							cur_cell_idx = len(cells) - 1
						}
					}
				}
			}
		case .End_Elem:
			if in_cell && xr.depth < cell_depth {
				if cur_cell_idx >= 0 {
					cells[cur_cell_idx].close_hi = tok.hi
				}
				in_cell = false
				cur_cell_idx = -1
			} else if saw_row && xr.depth < row_depth {
				row_close_lo = tok.lo
			}
		}
	}

	splices := make([dynamic]edit.Splice, allocator)
	defer delete(splices)
	bufs := make([dynamic][]u8, allocator)
	defer {
		for b in bufs { delete(b, allocator) }
		delete(bufs)
	}
	repl := make([dynamic]u8, allocator)
	defer delete(repl)
	cell_xml := make([dynamic]u8, allocator)
	defer delete(cell_xml)

	// Match sorted `edits` against existing `cells` spans.
	ei := 0
	for cs in cells {
		if ei >= len(edits) || u64(edits[ei].col) > cs.col_end {
			continue
		}
		// Find range `[ei ..< ej)` of edits inside `[cs.col_start, cs.col_end]`.
		ej := ei
		for ej < len(edits) && u64(edits[ej].col) <= cs.col_end {
			ej += 1
		}
		if ej > ei {
			if cs.is_covered {
				return edit.refuse(.Invalid_Result, "cannot edit covered merged cell in ODS")
			}
			clear(&repl)
			elem_bytes := body[cs.open_lo:cs.close_hi]
			cur := cs.col_start
			for k in ei ..< ej {
				ce := edits[k]
				c_u64 := u64(ce.col)
				if c_u64 > cur {
					ods_emit_with_repeat(&repl, elem_bytes, cs.open_lo, cs.open_hi, cs.self_closing, cs.has_rep_attr, cs.rep_attr_lo, cs.rep_attr_hi, cs.rep_attr_nm, c_u64 - cur) or_return
				}
				ods_format_patched_cell(&cell_xml, elem_bytes, ce, allocator) or_return
				append(&repl, ..cell_xml[:]) or_return
				cur = c_u64 + 1
			}
			if cur <= cs.col_end {
				ods_emit_with_repeat(&repl, elem_bytes, cs.open_lo, cs.open_hi, cs.self_closing, cs.has_rep_attr, cs.rep_attr_lo, cs.rep_attr_hi, cs.rep_attr_nm, cs.col_end - cur + 1) or_return
			}
			push_splice_copy(&splices, &bufs, cs.open_lo, cs.close_hi, repl[:], allocator) or_return
			ei = ej
		}
	}

	// Trailing edits past `col_cursor`.
	if ei < len(edits) {
		clear(&repl)
		any_trailing := false
		for k in ei ..< len(edits) {
			ce := edits[k]
			if ce.val.kind == .Clear && ce.formula_kind != .Set && ce.comment_kind != .Set {
				continue
			}
			if !any_trailing && row_self_closing {
				append(&repl, '>') or_return
			}
			any_trailing = true
			target_col := u64(ce.col)
			if target_col > col_cursor {
				gap := target_col - col_cursor
				if gap == 1 {
					append(&repl, ..transmute([]u8)string(`<table:table-cell/>`)) or_return
				} else {
					nbuf: [32]u8
					nk := spell.put_u64(raw_data(nbuf[:]), gap)
					append(&repl, ..transmute([]u8)string(`<table:table-cell table:number-columns-repeated="`)) or_return
					append(&repl, ..nbuf[:nk]) or_return
					append(&repl, ..transmute([]u8)string(`"/>`)) or_return
				}
			}
			ods_format_patched_cell(&cell_xml, nil, ce, allocator) or_return
			append(&repl, ..cell_xml[:]) or_return
			col_cursor = target_col + 1
		}
		if any_trailing {
			if row_self_closing {
				append(&repl, ..transmute([]u8)string(`</table:table-row>`)) or_return
				push_splice_copy(&splices, &bufs, row_open_hi - 2, row_open_hi, repl[:], allocator) or_return
			} else {
				push_splice_copy(&splices, &bufs, row_close_lo, row_close_lo, repl[:], allocator) or_return
			}
		}
	}

	if len(splices) == 0 {
		append(dst, ..row_xml) or_return
		return nil
	}
	patched, recs, rew := edit.apply_splices(row_xml, splices[:], allocator) or_return
	defer delete(patched, allocator)
	delete(recs, allocator)
	delete(rew, allocator)
	append(dst, ..patched) or_return
	return nil
}

// Surgically patches `content.xml` across all modified sheets in `plans`.
@(private, require_results, optimization_mode = "favor_size")
ods_patch_content_xml :: proc(
	xml_bytes: []u8,
	plans: []Sheet_Patch_Plan,
	allocator: runtime.Allocator,
) -> (out: []u8, err: edit.Error) {
	// Map 0-based `<table:table>` index -> plan index and check whether any formula is inserted.
	plan_by_table := make(map[int]int, len(plans), allocator)
	defer delete(plan_by_table)
	need_xmlns_of := false
	any_plan_dirty := false

	for &pl, pi in plans {
		if len(pl.cell_edits) == 0 && len(pl.deleted_rows) == 0 && len(pl.appended_rows) == 0 {
			continue
		}
		any_plan_dirty = true
		tidx, tok := parse_uint_range(pl.target, 0, u64(max(int)))
		if !tok {
			return nil, edit.refuse(.Invalid_Result, "ODS sheet map missing target table index")
		}
		reserve(&plan_by_table, len(plan_by_table) + 1) or_return
		plan_by_table[int(tidx)] = pi

		if len(pl.cell_edits) > 1 {
			base_sort.by(pl.cell_edits[:], proc(a, b: Cell_Patch) -> bool {
				return a.row_num < b.row_num || (a.row_num == b.row_num && a.col < b.col)
			})
		}
		if len(pl.deleted_rows) > 1 {
			base_sort.ordered(pl.deleted_rows[:])
		}
		if len(pl.appended_rows) > 1 {
			base_sort.by(pl.appended_rows[:], proc(a, b: Row_Append_Patch) -> bool {
				return a.row_num < b.row_num
			})
		}
		for ce in pl.cell_edits {
			if ce.formula_kind == .Set { need_xmlns_of = true }
		}
		for ar in pl.appended_rows {
			for ac in ar.cells {
				if ac.formula_kind == .Set { need_xmlns_of = true }
			}
		}
	}

	if !any_plan_dirty {
		cp := slice.clone(xml_bytes, allocator) or_return
		return cp, nil
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, xml_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, edit.refuse(.Invalid_Result, "malformed ODS content.xml")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom
	body := xr.src
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	val_attr_buf := make([dynamic]u8, allocator)
	defer delete(val_attr_buf)

	styles: Ods_Style_State
	ods_style_init(&styles, true, false, allocator)
	defer ods_style_destroy(&styles)

	has_doc_root := false
	doc_open_hi := 0
	doc_self_closing := false
	has_xmlns_of := false

	in_spreadsheet := false
	ss_depth := 0
	table_idx := 0
	in_target_table := false
	table_depth := 0
	cur_tscan_idx := -1

	in_row := false
	row_depth := 0
	cur_row_idx := -1
	in_cell := false
	cell_depth := 0
	in_cell_p := false
	cell_p_depth := 0
	in_annot := false
	annot_depth := 0

	tscans := make([dynamic]Ods_Table_Scan, allocator)
	defer {
		for &ts in tscans { delete(ts.rows) }
		delete(tscans)
	}

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, edit.refuse(.Invalid_Result, "malformed ODS content.xml")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if !has_doc_root && xr.depth <= 1 && loc == "document-content" {
				has_doc_root = true
				doc_open_hi = tok.hi
				doc_self_closing = tok.self_closing
				for a in xml_attrs(&xr) {
					if a.name == "xmlns:of" {
						has_xmlns_of = true
						break
					}
				}
				continue
			}
			if !in_spreadsheet {
				if loc == "spreadsheet" && !tok.self_closing {
					in_spreadsheet = true
					ss_depth = xr.depth
				} else {
					if serr := ods_style_start(&styles, &xr, tok, loc, &scratch); serr != nil {
						if ae, is_ae := serr.(runtime.Allocator_Error); is_ae { return nil, ae }
						return nil, edit.refuse(.Invalid_Result, "malformed ODS styles in content.xml")
					}
				}
				continue
			}

			if !in_target_table {
				cur_d := xr.depth + (1 if tok.self_closing else 0)
				if loc == "table" && cur_d == ss_depth + 1 {
					idx := table_idx
					table_idx += 1
					if pi, wanted := plan_by_table[idx]; wanted {
						ts := Ods_Table_Scan{
							plan_idx        = pi,
							table_open_lo   = tok.lo,
							table_open_hi   = tok.hi,
							table_close_lo  = tok.hi,
							table_self      = tok.self_closing,
							insert_rows_off = tok.hi,
							next_row_num    = 1,
							rows            = make([dynamic]Ods_Row_Span, allocator),
						}
						append(&tscans, ts) or_return
						if !tok.self_closing {
							in_target_table = true
							table_depth = xr.depth
							cur_tscan_idx = len(tscans) - 1
						}
					}
				}
				continue
			}

			if !in_row {
				if loc == "table-row" {
					rep := u64(1)
					rhidden := false
					has_vis := false
					has_rep := false
					rep_lo, rep_hi := 0, 0
					rep_nm := "table:number-rows-repeated"
					attrs := xml_attrs(&xr)
					for a in attrs {
						aloc := xml_attr_local(a)
						if aloc == "number-rows-repeated" {
							rv, rverr := xml_attr_value(a, &scratch)
							if rverr != nil { return nil, edit.refuse(.Invalid_Result, "malformed ODS row repeat attribute") }
							parsed, pok := parse_uint_range(rv, 1, max(u64))
							if !pok { return nil, edit.refuse(.Invalid_Result, "invalid ODS row repeat count") }
							rep = parsed
							has_rep = true
							rep_lo = a.lo
							for rep_lo > tok.lo && (body[rep_lo - 1] == ' ' || body[rep_lo - 1] == '\t') {
								rep_lo -= 1
							}
							rep_hi = a.hi
							rep_nm = a.name
						} else if aloc == "visibility" {
							vv, vverr := xml_attr_value(a, &scratch)
							if vverr == nil {
								rhidden = ods_visibility_is_hidden(vv)
								has_vis = true
							}
						} else if aloc == "style-name" && !has_vis && !rhidden {
							sn, sverr := xml_attr_value(a, &scratch)
							if sverr == nil && (sn in styles.hidden_rows) { rhidden = true }
						}
					}
					ts := &tscans[cur_tscan_idx]
					row_start := ts.next_row_num
					row_end := max(u64) if rep - 1 > max(u64) - row_start else row_start + rep - 1
					ts.next_row_num = max(u64) if rep > max(u64) - ts.next_row_num else ts.next_row_num + rep

					append(&ts.rows, Ods_Row_Span{
						row_start    = row_start,
						row_end      = row_end,
						open_lo      = tok.lo,
						open_hi      = tok.hi,
						close_hi     = tok.hi,
						self_closing = tok.self_closing,
						hidden       = rhidden,
						has_rep_attr = has_rep,
						rep_attr_lo  = rep_lo,
						rep_attr_hi  = rep_hi,
						rep_attr_nm  = rep_nm,
					}) or_return
					if tok.self_closing {
						if xr.depth == table_depth {
							ts.insert_rows_off = tok.hi
						}
					} else {
						in_row = true
						row_depth = xr.depth
						cur_row_idx = len(ts.rows) - 1
						in_cell = false
						in_annot = false
					}
				}
				continue
			}

			// Inside `<table:table-row>`: inspect direct cells only to record `has_data` for append collision checks,
			// ignoring any nested `<table:table>` inside `<office:annotation>`.
			if !in_cell {
				cur_d := xr.depth + (1 if tok.self_closing else 0)
				if cur_d == row_depth + 1 && (loc == "table-cell" || loc == "covered-table-cell") {
					if loc == "table-cell" {
						ca, cerr := ods_read_cell_attrs(xml_attrs(&xr), false, &scratch, &val_attr_buf)
						if cerr == nil && (ca.has_formula || ca.has_val_attr || (ca.vtype != .None && ca.vtype != .Void)) {
							tscans[cur_tscan_idx].rows[cur_row_idx].has_data = true
						}
					}
					if !tok.self_closing {
						in_cell = true
						cell_depth = xr.depth
						in_cell_p = false
						in_annot = false
					}
				}
			} else if !in_annot {
				cur_d := xr.depth + (1 if tok.self_closing else 0)
				if cur_d == cell_depth + 1 {
					if loc == "annotation" && !tok.self_closing {
						tscans[cur_tscan_idx].rows[cur_row_idx].has_data = true
						in_annot = true
						annot_depth = xr.depth
					} else if (loc == "p" || loc == "h") && !tok.self_closing {
						in_cell_p = true
						cell_p_depth = xr.depth
					}
				}
			}

		case .Text:
			if in_row && in_cell && in_cell_p && !in_annot && cur_tscan_idx >= 0 && cur_row_idx >= 0 && len(tok.text) > 0 {
				tscans[cur_tscan_idx].rows[cur_row_idx].has_data = true
			}

		case .End_Elem:
			if !in_spreadsheet {
				_ = ods_style_end(&styles, xr.depth)
			}
			if in_annot && xr.depth < annot_depth {
				in_annot = false
			}
			if in_cell_p && xr.depth < cell_p_depth {
				in_cell_p = false
			}
			if in_cell && xr.depth < cell_depth {
				in_cell = false
				in_cell_p = false
				in_annot = false
			}
			if in_row && xr.depth < row_depth {
				ts := &tscans[cur_tscan_idx]
				ts.rows[cur_row_idx].close_hi = tok.hi
				if xr.depth == table_depth {
					ts.insert_rows_off = tok.hi
				}
				in_row = false
				cur_row_idx = -1
			} else if in_target_table {
				if xr.depth == table_depth {
					loc := xml_tok_local(tok)
					if loc == "table-rows" {
						tscans[cur_tscan_idx].insert_rows_off = tok.lo
					} else if loc == "table-header-rows" || loc == "table-row-group" {
						tscans[cur_tscan_idx].insert_rows_off = tok.hi
					}
				}
				if xr.depth < table_depth {
					ts := &tscans[cur_tscan_idx]
					ts.table_close_lo = tok.lo
					if ts.insert_rows_off == ts.table_open_hi {
						ts.insert_rows_off = tok.lo
					}
					in_target_table = false
					cur_tscan_idx = -1
				}
			}
			if in_spreadsheet && xr.depth < ss_depth {
				in_spreadsheet = false
			}
		}
	}

	if len(tscans) != len(plan_by_table) {
		return nil, edit.refuse(.Invalid_Result, "target worksheet missing from ODS content.xml")
	}

	splices := make([dynamic]edit.Splice, allocator)
	defer delete(splices)
	bufs := make([dynamic][]u8, allocator)
	defer {
		for b in bufs { delete(b, allocator) }
		delete(bufs)
	}
	repl := make([dynamic]u8, allocator)
	defer delete(repl)
	single_row := make([dynamic]u8, allocator)
	defer delete(single_row)

	// 1. Splice `xmlns:of` onto `<office:document-content>` if inserting a formula and absent.
	if need_xmlns_of && has_doc_root && !has_xmlns_of && !doc_self_closing {
		ins_at := doc_open_hi - 1
		append(&splices, edit.Splice{
			lo   = u64(bom + ins_at),
			hi   = u64(bom + ins_at),
			text = transmute([]u8)string(ODS_OF_NS_DECL),
		}) or_return
	}

	// 2. Patch each scanned table.
	for &ts in tscans {
		pl := &plans[ts.plan_idx]

		// Build per-row operation lookup for this table.
		Row_Op :: struct {
			row_num:   u32,
			deleted:   bool,
			is_append: bool,
			edits:     []Cell_Patch,
		}
		ops := make([dynamic]Row_Op, allocator)
		defer delete(ops)

		append_set := make(map[u32]struct{}, len(pl.appended_rows), allocator)
		defer delete(append_set)
		for ar in pl.appended_rows {
			reserve(&append_set, len(append_set) + 1) or_return
			append_set[ar.row_num] = {}
		}

		del_set := make(map[u32]struct{}, len(pl.deleted_rows), allocator)
		defer delete(del_set)
		for dr in pl.deleted_rows {
			reserve(&del_set, len(del_set) + 1) or_return
			del_set[dr] = {}
			if !(dr in append_set) {
				append(&ops, Row_Op{row_num = dr, deleted = true}) or_return
			}
		}

		// Group cell_edits by row_num.
		ci := 0
		for ci < len(pl.cell_edits) {
			rn := pl.cell_edits[ci].row_num
			ce_end := ci + 1
			for ce_end < len(pl.cell_edits) && pl.cell_edits[ce_end].row_num == rn {
				ce_end += 1
			}
			append(&ops, Row_Op{row_num = rn, edits = pl.cell_edits[ci:ce_end]}) or_return
			ci = ce_end
		}

		for ar in pl.appended_rows {
			append(&ops, Row_Op{row_num = ar.row_num, is_append = true, edits = ar.cells}) or_return
		}

		if len(ops) > 1 {
			base_sort.by(ops[:], proc(a, b: Row_Op) -> bool { return a.row_num < b.row_num })
		}

		// Find the highest surviving physical row in this table so deleted rows that precede any
		// surviving row (e.g. a later hidden row or remaining repeated tail) emit empty placeholder
		// rows instead of shifting later rows upward.
		has_surviving := false
		max_surviving_row := u64(0)
		for ri := len(ts.rows) - 1; ri >= 0; ri -= 1 {
			rs := ts.rows[ri]
			cand := rs.row_end
			for cand >= rs.row_start {
				if cand <= u64(max(u32)) && (u32(cand) in del_set) {
					if cand == 0 {
						break
					}
					cand -= 1
				} else {
					max_surviving_row = cand
					has_surviving = true
					break
				}
			}
			if has_surviving {
				break
			}
		}
		for op in ops {
			if !op.deleted && (!has_surviving || u64(op.row_num) > max_surviving_row) {
				max_surviving_row = u64(op.row_num)
				has_surviving = true
			}
		}

		flush_empty_rows :: proc(dst: ^[dynamic]u8, count: ^u64) -> runtime.Allocator_Error {
			n := count^
			if n == 0 {
				return nil
			}
			count^ = 0
			if n == 1 {
				append(dst, ..transmute([]u8)string(`<table:table-row/>`)) or_return
				return nil
			}
			nbuf: [32]u8
			nk := spell.put_u64(raw_data(nbuf[:]), n)
			append(dst, ..transmute([]u8)string(`<table:table-row table:number-rows-repeated="`)) or_return
			append(dst, ..nbuf[:nk]) or_return
			append(dst, ..transmute([]u8)string(`"/>`)) or_return
			return nil
		}

		// Apply operations overlapping existing `ts.rows` spans (splitting repeated rows in place).
		oi := 0
		for rs in ts.rows {
			if oi >= len(ops) || u64(ops[oi].row_num) > rs.row_end {
				continue
			}
			oj := oi
			for oj < len(ops) && u64(ops[oj].row_num) <= rs.row_end {
				oj += 1
			}
			if oj > oi {
				// Validate append collisions against existing surviving rows.
				for k in oi ..< oj {
					if ops[k].is_append && !(ops[k].row_num in del_set) {
						if rs.hidden {
							return nil, edit.refuse(.Bad_Position, "cannot append row onto an existing hidden row")
						}
						if rs.has_data {
							return nil, edit.refuse(.Bad_Position, "cannot append row: target physical row already contains data or formulas")
						}
					}
				}

				clear(&repl)
				elem_bytes := body[rs.open_lo:rs.close_hi]
				cur := rs.row_start
				pending_ph := u64(0)
				for k in oi ..< oj {
					op := ops[k]
					r_u64 := u64(op.row_num)
					if r_u64 > cur {
						flush_empty_rows(&repl, &pending_ph) or_return
						ods_emit_with_repeat(&repl, elem_bytes, rs.open_lo, rs.open_hi, rs.self_closing, rs.has_rep_attr, rs.rep_attr_lo, rs.rep_attr_hi, rs.rep_attr_nm, r_u64 - cur) or_return
					}
					if op.deleted {
						if has_surviving && r_u64 < max_surviving_row && !pl.compact_deleted_rows {
							pending_ph += 1
						} else {
							flush_empty_rows(&repl, &pending_ph) or_return
						}
					} else if op.is_append {
						flush_empty_rows(&repl, &pending_ph) or_return
						ods_format_new_row(&repl, op.edits, allocator) or_return
					} else {
						flush_empty_rows(&repl, &pending_ph) or_return
						clear(&single_row)
						ods_emit_with_repeat(&single_row, elem_bytes, rs.open_lo, rs.open_hi, rs.self_closing, rs.has_rep_attr, rs.rep_attr_lo, rs.rep_attr_hi, rs.rep_attr_nm, 1) or_return
						ods_patch_single_row(&repl, single_row[:], op.edits, allocator) or_return
					}
					cur = r_u64 + 1
				}
				flush_empty_rows(&repl, &pending_ph) or_return
				if cur <= rs.row_end {
					ods_emit_with_repeat(&repl, elem_bytes, rs.open_lo, rs.open_hi, rs.self_closing, rs.has_rep_attr, rs.rep_attr_lo, rs.rep_attr_hi, rs.rep_attr_nm, rs.row_end - cur + 1) or_return
				}
				push_splice_copy(&splices, &bufs, bom + rs.open_lo, bom + rs.close_hi, repl[:], allocator) or_return
				oi = oj
			}
		}

		// Trailing edits / appended rows past `ts.next_row_num`.
		if oi < len(ops) {
			clear(&repl)
			if ts.table_self {
				append(&repl, '>') or_return
			}
			row_cur := ts.next_row_num
			any_written := false
			for k in oi ..< len(ops) {
				op := ops[k]
				if op.deleted {
					continue
				}
				r_u64 := u64(op.row_num)
				if r_u64 > row_cur {
					gap := r_u64 - row_cur
					if gap == 1 {
						append(&repl, ..transmute([]u8)string(`<table:table-row/>`)) or_return
					} else {
						nbuf: [32]u8
						nk := spell.put_u64(raw_data(nbuf[:]), gap)
						append(&repl, ..transmute([]u8)string(`<table:table-row table:number-rows-repeated="`)) or_return
						append(&repl, ..nbuf[:nk]) or_return
						append(&repl, ..transmute([]u8)string(`"/>`)) or_return
					}
				}
				ods_format_new_row(&repl, op.edits, allocator) or_return
				row_cur = r_u64 + 1
				any_written = true
			}
			if any_written {
				if ts.table_self {
					append(&repl, ..transmute([]u8)string(`</table:table>`)) or_return
					push_splice_copy(&splices, &bufs, bom + ts.table_open_hi - 2, bom + ts.table_open_hi, repl[:], allocator) or_return
				} else {
					push_splice_copy(&splices, &bufs, bom + ts.insert_rows_off, bom + ts.insert_rows_off, repl[:], allocator) or_return
				}
			}
		}
	}

	if len(splices) == 0 {
		cp := slice.clone(xml_bytes, allocator) or_return
		return cp, nil
	}
	patched, recs, rew := edit.apply_splices(xml_bytes, splices[:], allocator) or_return
	delete(recs, allocator)
	delete(rew, allocator)
	return patched, nil
}

when ODIN_TEST {
	// Test-only wrapper exercising `ods_patch_content_xml` when a plan both deletes `row_num`
	// and appends a replacement row at the same physical `row_num` before a surviving trailing row.
	test_ods_patch_delete_and_append_same_row :: proc(
		xml_bytes: []u8,
		row_num: u32,
		k_val: string,
		v_val: i64,
		allocator := context.allocator,
	) -> (out: []u8, err: edit.Error) {
		del_rows := make([dynamic]u32, allocator)
		defer delete(del_rows)
		append(&del_rows, row_num) or_return

		cells := make([]Cell_Patch, 2, allocator)
		defer delete(cells, allocator)
		cells[0] = Cell_Patch{row_num = row_num, col = 0, val_edited = true, val = {kind = .String, s = k_val}}
		cells[1] = Cell_Patch{row_num = row_num, col = 1, val_edited = true, val = {kind = .Int, i = v_val}}

		app_rows := make([dynamic]Row_Append_Patch, allocator)
		defer delete(app_rows)
		append(&app_rows, Row_Append_Patch{row_num = row_num, cells = cells}) or_return

		plans := [1]Sheet_Patch_Plan{{
			target        = "0",
			deleted_rows  = del_rows,
			appended_rows = app_rows,
		}}
		return ods_patch_content_xml(xml_bytes, plans[:], allocator)
	}
}
