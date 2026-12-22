package sheet

import "base:runtime"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/ops/edit"

// Workbook-level surgical edit helpers for `.xlsx`/`.xlsm` and `.ods`:
// - Mid-sheet row compaction (`xlsx_compact_rows_xml`)
// - New ZIP part allocation, relationship patching, `[Content_Types].xml` patching
// - `--all-sheets` worksheet rename / delete / add for both XLSX and ODS.

@(private)
Added_Zip_Part :: struct {
	name: string,
	data: []u8,
}

@(private)
Added_Override :: struct {
	part_name:    string, // with leading `/`, e.g. `"/xl/comments1.xml"`
	content_type: string,
}

@(private)
Added_Rel :: struct {
	rel_type: string,
	target:   string,
	out_id:   string, // populated by `xlsx_patch_rels_multi_xml`
}

@(private)
Sheet_Rename :: struct {
	old_name: string,
	new_name: string,
}

@(private)
Sheet_Delete :: struct {
	name:   string,
	target: string,
}

@(private)
Sheet_Add :: struct {
	name:   string,
	handle: edit.Handle,
}

@(private)
Workbook_Edits :: struct {
	renames: [dynamic]Sheet_Rename,
	deletes: [dynamic]Sheet_Delete,
	adds:    [dynamic]Sheet_Add,
}

@(private, optimization_mode = "favor_size")
workbook_edits_destroy :: proc(wb: ^Workbook_Edits) {
	delete(wb.renames)
	delete(wb.deletes)
	delete(wb.adds)
	wb^ = {}
}

@(private, optimization_mode = "favor_size")
workbook_edits_has_changes :: proc "contextless" (wb: ^Workbook_Edits) -> bool {
	return len(wb.renames) > 0 || len(wb.deletes) > 0 || len(wb.adds) > 0
}

// Finds the smallest 1-based `<prefix><K><suffix>` path not present in `z` or `added_parts`.
@(private, require_results, optimization_mode = "favor_size")
pick_unused_zip_part :: proc(
	z: ^Zip_Archive,
	added_parts: []Added_Zip_Part,
	prefix: string,
	suffix: string,
	allocator: runtime.Allocator,
) -> (path: string, err: runtime.Allocator_Error) {
	buf := make([dynamic]u8, 0, len(prefix) + len(suffix) + 12, allocator)
	defer delete(buf)

	for k := 1; ; k += 1 {
		clear(&buf)
		append(&buf, ..transmute([]u8)prefix) or_return
		nbuf: [24]u8
		nk := spell.put_i64(raw_data(nbuf[:]), i64(k))
		append(&buf, ..nbuf[:nk]) or_return
		append(&buf, ..transmute([]u8)suffix) or_return
		cand := string(buf[:])

		if _, exists := zip_find(z, cand); exists {
			continue
		}
		dup := false
		for ap in added_parts {
			if spell.ascii_eq_fold(ap.name, cand) {
				dup = true
				break
			}
		}
		if !dup {
			return strings.clone(cand, allocator)
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
count_deleted_before :: proc "contextless" (deleted_sorted: []u32, r: u32) -> u32 {
	lo, hi := 0, len(deleted_sorted)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if deleted_sorted[mid] < r {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return u32(lo)
}

// Shifts physical `<row r="...">`, `<c r="...">`, and `<dimension ref="..."/>` upward after
// mid-sheet rows in `deleted_rows` (sorted ascending) were removed by `xlsx_patch_worksheet_xml`.
@(private, require_results, optimization_mode = "favor_size")
xlsx_compact_rows_xml :: proc(
	ws_bytes: []u8,
	deleted_rows: []u32,
	allocator: runtime.Allocator,
) -> (out: []u8, err: edit.Error) {
	if len(deleted_rows) == 0 {
		cp := slice.clone(ws_bytes, allocator) or_return
		return cp, nil
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, ws_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, edit.refuse(.Invalid_Result, "malformed worksheet XML")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	out_buf := make([dynamic]u8, 0, len(ws_bytes), allocator)
	defer if err != nil { delete(out_buf) }
	copy_from := 0
	changed := false
	rbuf: [72]u8

	in_sd := false
	sd_depth := 0

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, edit.refuse(.Invalid_Result, "malformed worksheet XML")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			cur_d := xr.depth + (1 if tok.self_closing else 0)
			if !in_sd && cur_d == 2 {
				if loc == "dimension" {
					if ra, has_r := xml_find_attr(xml_attrs(&xr), "ref"); has_r {
						if rv, verr := xml_attr_value(ra, &scratch); verr == nil {
							_, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(rv)
							if rok && !has_sh && rlo > 0 && rhi >= rlo {
								s_lo := count_deleted_before(deleted_rows, rlo)
								s_hi := count_deleted_before(deleted_rows, rhi)
								new_rlo := rlo - s_lo if rlo > s_lo else 1
								new_rhi := rhi - s_hi if rhi > s_hi else 1
								if new_rhi < new_rlo { new_rhi = new_rlo }
								if new_rlo != rlo || new_rhi != rhi {
									b1, b2: [32]u8
									s1 := format_a1_ref(u32(clo), new_rlo, &b1)
									rk := copy(rbuf[:], s1)
									if clo != chi || new_rlo != new_rhi {
										rbuf[rk] = ':'; rk += 1
										rk += copy(rbuf[rk:], format_a1_ref(u32(chi), new_rhi, &b2))
									}
									append(&out_buf, ..ws_bytes[copy_from:bom + ra.val_lo]) or_return
									append(&out_buf, ..rbuf[:rk]) or_return
									copy_from = bom + ra.val_hi
									changed = true
								}
							}
						}
					}
				} else if loc == "sheetData" && !tok.self_closing {
					in_sd = true
					sd_depth = xr.depth
				} else if loc == "hyperlinks" || loc == "tableParts" || loc == "autoFilter" ||
					loc == "dataValidations" || loc == "conditionalFormatting" ||
					loc == "drawing" || loc == "legacyDrawing" {
					return nil, edit.refuse(.Bad_Order, "mid-sheet row delete is unsupported on worksheets with row-indexed metadata")
				}
			} else if in_sd {
				if loc == "row" && cur_d == sd_depth + 1 {
					if ra, has_r := xml_find_attr(xml_attrs(&xr), "r"); has_r {
						if rv, verr := xml_attr_value(ra, &scratch); verr == nil {
							if rnum, rok := parse_uint_range(rv, 1, u64(MAX_SHEET_ROWS)); rok {
								sh := count_deleted_before(deleted_rows, u32(rnum))
								if sh > 0 {
									nk := spell.put_i64(raw_data(rbuf[:]), i64(u32(rnum) - sh))
									append(&out_buf, ..ws_bytes[copy_from:bom + ra.val_lo]) or_return
									append(&out_buf, ..rbuf[:nk]) or_return
									copy_from = bom + ra.val_hi
									changed = true
								}
							}
						}
					}
				} else if loc == "c" && cur_d == sd_depth + 2 {
					if ra, has_r := xml_find_attr(xml_attrs(&xr), "r"); has_r {
						if rv, verr := xml_attr_value(ra, &scratch); verr == nil {
							if c, rnum, rok := parse_cell_ref(rv); rok && rnum <= u64(MAX_SHEET_ROWS) {
								sh := count_deleted_before(deleted_rows, u32(rnum))
								if sh > 0 {
									cbuf: [32]u8
									ref := format_a1_ref(u32(c), u32(rnum) - sh, &cbuf)
									append(&out_buf, ..ws_bytes[copy_from:bom + ra.val_lo]) or_return
									append(&out_buf, ..transmute([]u8)ref) or_return
									copy_from = bom + ra.val_hi
									changed = true
								}
							}
						}
					}
				}
			}
		case .End_Elem:
			if in_sd && xr.depth < sd_depth {
				in_sd = false
			}
		}
	}

	if !changed {
		delete(out_buf)
		cloned, cerr := slice.clone(ws_bytes, allocator)
		return cloned, cerr
	}
	append(&out_buf, ..ws_bytes[copy_from:]) or_return
	return out_buf[:], nil
}

// Patches an OOXML `.rels` file: removes `/calcChain` (if `drop_calc_chain`), removes any
// `<Relationship>` whose `Id` is in `drop_ids`, and appends `adds` with freshly allocated `rId<K>`
// values (stored into `adds[i].out_id`, owned by `allocator`).
@(private = "file", optimization_mode = "favor_size")
check_unique_sheet_name :: proc(seen: ^map[string]struct{}, name: string, fold: bool, alloc: runtime.Allocator) -> edit.Error {
	key: string
	kerr: runtime.Allocator_Error
	if fold {
		key, kerr = strings.to_lower(name, alloc)
	} else {
		key, kerr = strings.clone(name, alloc)
	}
	if kerr != nil { return kerr }
	if key in seen^ {
		delete(key, alloc)
		return edit.refuse(.Bad_Name, "duplicate worksheet name")
	}
	if rerr := reserve(seen, len(seen^) + 1); rerr != nil {
		delete(key, alloc)
		return rerr
	}
	seen^[key] = {}
	return nil
}

// Rewrites sheet-qualified references (`OldSheet!` / `'Old Sheet'!` or ODF `OldSheet.` / `$'Old Sheet'.`)
// inside a formula or defined-name expression. Also reports whether any deleted sheet name was referenced.
@(private = "file", require_results, optimization_mode = "favor_size")
rewrite_sheet_refs_in_expr :: proc(
	expr: string,
	renames: []Sheet_Rename,
	deletes: []Sheet_Delete,
	sep: u8,
	dst: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> (changed: bool, hits_deleted: bool, err: runtime.Allocator_Error) {
	clear(dst)
	if len(expr) == 0 || (len(renames) == 0 && len(deletes) == 0) {
		return false, false, nil
	}
	sheet_buf: [dynamic]u8
	sheet_buf.allocator = allocator
	defer delete(sheet_buf)
	b := transmute([]u8)expr
	n := len(b)
	i := 0
	for i < n {
		c := b[i]
		if c == '"' {
			end := skip_quoted_bytes(b, i, '"')
			append(dst, ..b[i:end]) or_return
			i = end
			continue
		}
		if c == '\'' {
			end := skip_quoted_bytes(b, i, '\'')
			if end < n && b[end] == sep {
				if sn, _, qok := parse_quoted_sheet_prefix(string(b[i:end + 1]), sep, &sheet_buf); qok {
					for d in deletes {
						if d.name == sn || (sep == '!' && spell.ascii_eq_fold(d.name, sn)) {
							hits_deleted = true
						}
					}
					for r in renames {
						if r.old_name == sn || (sep == '!' && spell.ascii_eq_fold(r.old_name, sn)) {
							append_quoted_sheet_name(dst, r.new_name) or_return
							append(dst, sep) or_return
							changed = true
							i = end + 1
							break
						}
					}
					if i == end + 1 { continue }
				}
			}
			append(dst, ..b[i:end]) or_return
			i = end
			continue
		}
		// Unquoted sheet identifier before `sep` (`Sheet1!` or `$Sheet1.`).
		if (c == '$' || is_formula_ident_byte(c)) && (i == 0 || !is_formula_ident_byte(b[i - 1])) {
			p := i + 1 if (c == '$' && sep == '.') else i
			ns := p
			for p < n && b[p] != sep && b[p] != '\'' && b[p] != '"' && b[p] != ':' && b[p] != ',' && b[p] != ';' &&
				b[p] != '(' && b[p] != ')' && b[p] != '[' && b[p] != ']' && b[p] != ' ' && b[p] != '+' && b[p] != '-' &&
				b[p] != '*' && b[p] != '/' && b[p] != '=' && b[p] != '<' && b[p] != '>' && b[p] != '&' {
				p += 1
			}
			if p > ns && p < n && b[p] == sep {
				sn := string(b[ns:p])
				for d in deletes {
					if d.name == sn || (sep == '!' && spell.ascii_eq_fold(d.name, sn)) {
						hits_deleted = true
					}
				}
				matched := false
				for r in renames {
					if r.old_name == sn || (sep == '!' && spell.ascii_eq_fold(r.old_name, sn)) {
						if ns > i { append(dst, '$') or_return }
						append_quoted_sheet_name(dst, r.new_name) or_return
						append(dst, sep) or_return
						changed = true
						matched = true
						i = p + 1
						break
					}
				}
				if matched { continue }
			}
		}
		append(dst, c) or_return
		i += 1
	}
	return changed, hits_deleted, nil
}

@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_rels_multi_xml :: proc(
	rels_bytes: []u8,
	drop_calc_chain: bool,
	drop_ids: []string,
	adds: []Added_Rel,
	allocator: runtime.Allocator,
) -> (out: []u8, changed: bool, err: edit.Error) {
	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, rels_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, false, edit.refuse(.Invalid_Result, "malformed relationships XML")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	sl: Xml_Splice_List
	xml_splice_init(&sl, allocator)
	defer xml_splice_destroy(&sl)

	used_ids := make(map[string]struct{}, 16, allocator)
	defer {
		for k in used_ids { delete(k, allocator) }
		delete(used_ids)
	}

	has_root := false
	root_self := false
	root_open_hi := 0
	root_close_lo := -1

	in_drop := false
	drop_depth := 0
	drop_lo := 0

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, false, edit.refuse(.Invalid_Result, "malformed relationships XML")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			cur_d := xr.depth + (1 if tok.self_closing else 0)
			if !has_root && cur_d == 1 && loc == "Relationships" {
				has_root = true
				root_self = tok.self_closing
				root_open_hi = tok.hi
			} else if loc == "Relationship" && cur_d == 2 {
				attrs := xml_attrs(&xr)
				id_val := ""
				if ia, has_i := xml_find_attr(attrs, "Id"); has_i {
					if iv, verr := xml_attr_value(ia, &scratch); verr == nil {
						id_val = iv
						if !(iv in used_ids) {
							cp := strings.clone(iv, allocator) or_return
							if rerr2 := reserve(&used_ids, len(used_ids) + 1); rerr2 != nil {
								delete(cp, allocator)
								return nil, false, rerr2
							}
							used_ids[cp] = {}
						}
					}
				}
				should_drop := false
				for did in drop_ids {
					if id_val == did {
						should_drop = true
						break
					}
				}
				if !should_drop && drop_calc_chain {
					if ta, has_t := xml_find_attr(attrs, "Type"); has_t {
						if tv, verr := xml_attr_value(ta, &scratch); verr == nil && strings.has_suffix(tv, "/calcChain") {
							should_drop = true
						}
					}
				}
				if should_drop {
					if tok.self_closing {
						xml_splice_push(&sl, bom + tok.lo, bom + tok.hi) or_return
					} else {
						in_drop = true
						drop_depth = xr.depth
						drop_lo = tok.lo
					}
				}
			}
		case .End_Elem:
			if in_drop && xr.depth < drop_depth {
				xml_splice_push(&sl, bom + drop_lo, bom + tok.hi) or_return
				in_drop = false
			} else if has_root && !root_self && xr.depth == 0 && xml_tok_local(tok) == "Relationships" {
				root_close_lo = tok.lo
			}
		}
	}

	if len(adds) > 0 {
		if !has_root || (!root_self && root_close_lo < 0) {
			return nil, false, edit.refuse(.Invalid_Result, "malformed relationships XML: missing Relationships root")
		}
		ins := make([dynamic]u8, allocator)
		defer delete(ins)
		next_id := 1
		for &ad in adds {
			id_buf: [32]u8
			chosen_id := ""
			for {
				copy(id_buf[:3], "rId")
				nk := spell.put_i64(raw_data(id_buf[3:]), i64(next_id))
				next_id += 1
				cand := string(id_buf[:3 + nk])
				if !(cand in used_ids) {
					chosen_id = cand
					break
				}
			}
			id_copy := strings.clone(chosen_id, allocator) or_return
			ad.out_id = id_copy
			append(&ins, ..transmute([]u8)string(`<Relationship Id="`)) or_return
			append(&ins, ..transmute([]u8)id_copy) or_return
			append(&ins, ..transmute([]u8)string(`" Type="`)) or_return
			xml_append_attr_escaped(&ins, ad.rel_type) or_return
			append(&ins, ..transmute([]u8)string(`" Target="`)) or_return
			xml_append_attr_escaped(&ins, ad.target) or_return
			append(&ins, ..transmute([]u8)string(`"/>`)) or_return
		}
		xml_splice_insert_elem_tail(&sl, root_self, bom + root_open_hi, bom + root_close_lo, `</Relationships>`, ins[:]) or_return
	}

	return xml_splice_apply(&sl, rels_bytes)
}

// Patches `[Content_Types].xml`: splices out `<Override>` entries matching `drop_parts`
// (paths without leading `/`) and appends `add_overrides` before `</Types>`.
@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_content_types_multi_xml :: proc(
	ct_bytes: []u8,
	drop_parts: []string,
	add_overrides: []Added_Override,
	allocator: runtime.Allocator,
) -> (out: []u8, changed: bool, err: edit.Error) {
	if len(drop_parts) == 0 && len(add_overrides) == 0 {
		return nil, false, nil
	}
	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, ct_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, false, edit.refuse(.Invalid_Result, "malformed [Content_Types].xml")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	sl: Xml_Splice_List
	xml_splice_init(&sl, allocator)
	defer xml_splice_destroy(&sl)

	has_types := false
	types_self := false
	types_open_hi := 0
	types_close_lo := -1

	in_ov := false
	ov_depth := 0
	ov_lo := 0

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, false, edit.refuse(.Invalid_Result, "malformed [Content_Types].xml")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			cur_d := xr.depth + (1 if tok.self_closing else 0)
			if !has_types && cur_d == 1 && loc == "Types" {
				has_types = true
				types_self = tok.self_closing
				types_open_hi = tok.hi
			} else if loc == "Override" && cur_d == 2 && len(drop_parts) > 0 {
				if pa, has_p := xml_find_attr(xml_attrs(&xr), "PartName"); has_p {
					if pv, verr := xml_attr_value(pa, &scratch); verr == nil {
						norm := pv[1:] if len(pv) > 0 && pv[0] == '/' else pv
						for dp in drop_parts {
							if spell.ascii_eq_fold(norm, dp) {
								if tok.self_closing {
									xml_splice_push(&sl, bom + tok.lo, bom + tok.hi) or_return
								} else {
									in_ov = true
									ov_depth = xr.depth
									ov_lo = tok.lo
								}
								break
							}
						}
					}
				}
			}
		case .End_Elem:
			if in_ov && xr.depth < ov_depth {
				xml_splice_push(&sl, bom + ov_lo, bom + tok.hi) or_return
				in_ov = false
			} else if has_types && !types_self && xr.depth == 0 && xml_tok_local(tok) == "Types" {
				types_close_lo = tok.lo
			}
		}
	}

	if len(add_overrides) > 0 {
		if !has_types || (!types_self && types_close_lo < 0) {
			return nil, false, edit.refuse(.Invalid_Result, "malformed [Content_Types].xml: missing Types root")
		}
		ins := make([dynamic]u8, allocator)
		defer delete(ins)
		for ao in add_overrides {
			append(&ins, ..transmute([]u8)string(`<Override PartName="`)) or_return
			xml_append_attr_escaped(&ins, ao.part_name) or_return
			append(&ins, ..transmute([]u8)string(`" ContentType="`)) or_return
			xml_append_attr_escaped(&ins, ao.content_type) or_return
			append(&ins, ..transmute([]u8)string(`"/>`)) or_return
		}
		xml_splice_insert_elem_tail(&sl, types_self, bom + types_open_hi, bom + types_close_lo, `</Types>`, ins[:]) or_return
	}

	return xml_splice_apply(&sl, ct_bytes)
}

@(private)
Xlsx_Added_Sheet_Ref :: struct {
	name: string,
	rid:  string,
}

// Patches `<sheets>` in `xl/workbook.xml`: renames, deletes, and appends `<sheet>` elements,
// validating final uniqueness (including untouched hidden sheets) and returning deleted `r:id`s.
@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_workbook_sheets_xml :: proc(
	wb_bytes: []u8,
	renames: []Sheet_Rename,
	deletes: []Sheet_Delete,
	adds: []Xlsx_Added_Sheet_Ref,
	deleted_rids_out: ^[dynamic]string,
	allocator: runtime.Allocator,
) -> (out: []u8, changed: bool, err: edit.Error) {
	if len(renames) == 0 && len(deletes) == 0 && len(adds) == 0 {
		return nil, false, nil
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, wb_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, false, edit.refuse(.Invalid_Result, "malformed workbook.xml")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	sl: Xml_Splice_List
	xml_splice_init(&sl, allocator)
	defer xml_splice_destroy(&sl)
	ebuf := make([dynamic]u8, allocator)
	defer delete(ebuf)

	final_names := make(map[string]struct{}, 8, allocator)
	defer {
		for k in final_names { delete(k, allocator) }
		delete(final_names)
	}

	check_unique_name :: proc(seen: ^map[string]struct{}, name: string, alloc: runtime.Allocator) -> edit.Error {
		return check_unique_sheet_name(seen, name, true, alloc)
	}

	has_sheets := false
	sheets_self := false
	sheets_open_hi := 0
	sheets_close_lo := -1
	in_sheets := false
	sheets_depth := 0
	max_sheet_id := u64(0)
	surviving_count := 0

	in_del_sheet := false
	del_sheet_depth := 0
	del_sheet_lo := 0

	rel_id_attr := "r:id"
	rel_id_attr_owned := ""
	defer delete(rel_id_attr_owned, allocator)
	has_xmlns_rel := false

	Active_Tab_Span :: struct {
		val_lo, val_hi: int,
		idx:            u64,
	}
	Defined_Name_Span :: struct {
		elem_lo, elem_hi:         int,
		body_lo, body_hi:         int,
		attr_val_lo, attr_val_hi: int,
		has_local_id:             bool,
		local_sheet_id:           u64,
	}
	old_to_new := make([dynamic]int, allocator)
	defer delete(old_to_new)
	active_tabs := make([dynamic]Active_Tab_Span, allocator)
	defer delete(active_tabs)
	defined_names := make([dynamic]Defined_Name_Span, allocator)
	defer delete(defined_names)

	in_book_views := false
	book_views_depth := 0
	in_def_names := false
	def_names_depth := 0
	in_def_name := false
	def_name_depth := 0
	cur_dn: Defined_Name_Span

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, false, edit.refuse(.Invalid_Result, "malformed workbook.xml")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			cur_d := xr.depth + (1 if tok.self_closing else 0)
			if cur_d == 1 && loc == "workbook" {
				for a in xml_attrs(&xr) {
					if strings.has_prefix(a.name, "xmlns:") && len(a.name) > 6 {
						if av, verr := xml_attr_value(a, &scratch); verr == nil &&
							av == "http://schemas.openxmlformats.org/officeDocument/2006/relationships" {
							delete(rel_id_attr_owned, allocator)
							rel_id_attr_owned = strings.concatenate({a.name[6:], ":id"}, allocator) or_return
							rel_id_attr = rel_id_attr_owned
							has_xmlns_rel = true
							break
						}
					}
				}
			} else if !in_book_views && cur_d == 2 && loc == "bookViews" && !tok.self_closing {
				in_book_views = true
				book_views_depth = xr.depth
			} else if in_book_views && cur_d == book_views_depth + 1 && loc == "workbookView" {
				if at_a, has_at := xml_find_attr(xml_attrs(&xr), "activeTab"); has_at {
					if atv, verr := xml_attr_value(at_a, &scratch); verr == nil {
						if at_idx, ok := parse_uint_range(atv, 0, max(u64)); ok {
							append(&active_tabs, Active_Tab_Span{val_lo = at_a.val_lo, val_hi = at_a.val_hi, idx = at_idx}) or_return
						}
					}
				}
			} else if !in_def_names && cur_d == 2 && loc == "definedNames" && !tok.self_closing {
				in_def_names = true
				def_names_depth = xr.depth
			} else if in_def_names && !in_def_name && cur_d == def_names_depth + 1 && loc == "definedName" {
				span := Defined_Name_Span{
					elem_lo = tok.lo,
					elem_hi = tok.hi,
					body_lo = tok.hi,
					body_hi = tok.hi,
				}
				if ls_a, has_ls := xml_find_attr(xml_attrs(&xr), "localSheetId"); has_ls {
					if lsv, verr := xml_attr_value(ls_a, &scratch); verr == nil {
						if ls_idx, ok := parse_uint_range(lsv, 0, max(u64)); ok {
							span.has_local_id = true
							span.attr_val_lo = ls_a.val_lo
							span.attr_val_hi = ls_a.val_hi
							span.local_sheet_id = ls_idx
						}
					}
				}
				if tok.self_closing {
					append(&defined_names, span) or_return
				} else {
					in_def_name = true
					def_name_depth = xr.depth
					cur_dn = span
				}
			} else if !has_sheets && cur_d == 2 && loc == "sheets" {
				has_sheets = true
				sheets_self = tok.self_closing
				sheets_open_hi = tok.hi
				if !tok.self_closing {
					in_sheets = true
					sheets_depth = xr.depth
				}
			} else if in_sheets && cur_d == sheets_depth + 1 && loc == "sheet" {
				attrs := xml_attrs(&xr)
				if !has_xmlns_rel {
					for a in attrs {
						if xml_attr_local(a) == "id" && a.name != "id" {
							rel_id_attr = a.name
							has_xmlns_rel = true
							break
						}
					}
				}
				if sa, has_s := xml_find_attr(attrs, "sheetId"); has_s {
					if sv, verr := xml_attr_value(sa, &scratch); verr == nil {
						if sid, sok := parse_uint_range(sv, 1, max(u64)); sok && sid > max_sheet_id {
							max_sheet_id = sid
						}
					}
				}
				name_a, has_name := xml_find_attr(attrs, "name")
				if !has_name {
					append(&old_to_new, surviving_count) or_return
					surviving_count += 1
					continue
				}
				sname, nerr := xml_attr_value(name_a, &scratch)
				if nerr != nil {
					return nil, false, edit.refuse(.Invalid_Result, "malformed sheet name in workbook.xml")
				}
				sname_copy := strings.clone(sname, allocator) or_return
				defer delete(sname_copy, allocator)

				is_deleted := false
				for d in deletes {
					if d.name == sname_copy {
						is_deleted = true
						break
					}
				}
				if is_deleted {
					append(&old_to_new, -1) or_return
					if ra, has_r := xml_find_attr(attrs, "r:id"); has_r {
						if rv, verr := xml_attr_value(ra, &scratch); verr == nil {
							rcp := strings.clone(rv, allocator) or_return
							if _, aerr := append(deleted_rids_out, rcp); aerr != nil {
								delete(rcp, allocator)
								return nil, false, aerr
							}
						}
					} else {
						// Match any prefixed `:id` attribute when prefix differs from `r:`.
						for a in attrs {
							if xml_attr_local(a) == "id" && a.name != "id" {
								if rv, verr := xml_attr_value(a, &scratch); verr == nil {
									rcp := strings.clone(rv, allocator) or_return
									if _, aerr := append(deleted_rids_out, rcp); aerr != nil {
										delete(rcp, allocator)
										return nil, false, aerr
									}
								}
								break
							}
						}
					}
					if tok.self_closing {
						xml_splice_push(&sl, bom + tok.lo, bom + tok.hi) or_return
					} else {
						in_del_sheet = true
						del_sheet_depth = xr.depth
						del_sheet_lo = tok.lo
					}
					continue
				}

				append(&old_to_new, surviving_count) or_return
				surviving_count += 1
				renamed_to := ""
				for r in renames {
					if r.old_name == sname_copy {
						renamed_to = r.new_name
						break
					}
				}
				if len(renamed_to) > 0 {
					check_unique_name(&final_names, renamed_to, allocator) or_return
					clear(&ebuf)
					xml_append_attr_escaped(&ebuf, renamed_to) or_return
					xml_splice_push_copy(&sl, bom + name_a.val_lo, bom + name_a.val_hi, ebuf[:]) or_return
				} else {
					check_unique_name(&final_names, sname_copy, allocator) or_return
				}
			}
		case .End_Elem:
			if in_del_sheet && xr.depth < del_sheet_depth {
				xml_splice_push(&sl, bom + del_sheet_lo, bom + tok.hi) or_return
				in_del_sheet = false
			} else if in_sheets && xr.depth < sheets_depth {
				in_sheets = false
				sheets_close_lo = tok.lo
			} else if in_book_views && xr.depth < book_views_depth {
				in_book_views = false
			} else if in_def_name && xr.depth < def_name_depth {
				cur_dn.body_hi = tok.lo
				cur_dn.elem_hi = tok.hi
				append(&defined_names, cur_dn) or_return
				in_def_name = false
			} else if in_def_names && xr.depth < def_names_depth {
				in_def_names = false
			}
		}
	}

	for ad in adds {
		check_unique_name(&final_names, ad.name, allocator) or_return
	}
	if surviving_count + len(adds) == 0 {
		return nil, false, edit.refuse(.Invalid_Result, "cannot delete all worksheets from workbook")
	}

	// Remap `<workbookView activeTab>` and `<definedName localSheetId>` when worksheets were deleted.
	if len(deletes) > 0 {
		final_total := u64(surviving_count + len(adds))
		for at in active_tabs {
			target_idx := u64(0)
			needs_update := false
			if at.idx < u64(len(old_to_new)) {
				mapped := old_to_new[int(at.idx)]
				target_idx = 0 if mapped < 0 else u64(mapped)
				needs_update = target_idx != at.idx
			} else if at.idx >= final_total {
				target_idx = 0
				needs_update = true
			}
			if needs_update {
				nbuf: [24]u8
				nk := spell.put_u64(raw_data(nbuf[:]), target_idx)
				xml_splice_push_copy(&sl, bom + at.val_lo, bom + at.val_hi, nbuf[:nk]) or_return
			}
		}
		for dn in defined_names {
			if dn.has_local_id && dn.local_sheet_id < u64(len(old_to_new)) {
				mapped := old_to_new[int(dn.local_sheet_id)]
				if mapped < 0 {
					xml_splice_push(&sl, bom + dn.elem_lo, bom + dn.elem_hi) or_return
					continue
				} else if u64(mapped) != dn.local_sheet_id {
					nbuf: [24]u8
					nk := spell.put_u64(raw_data(nbuf[:]), u64(mapped))
					xml_splice_push_copy(&sl, bom + dn.attr_val_lo, bom + dn.attr_val_hi, nbuf[:nk]) or_return
				}
			}
			if len(renames) > 0 && dn.body_hi > dn.body_lo {
				body_s := string(wb_bytes[bom + dn.body_lo:bom + dn.body_hi])
				if rchg, _, rerr := rewrite_sheet_refs_in_expr(body_s, renames, nil, '!', &ebuf, allocator); rerr != nil {
					return nil, false, rerr
				} else if rchg {
					xml_splice_push_copy(&sl, bom + dn.body_lo, bom + dn.body_hi, ebuf[:]) or_return
				}
			}
		}
	} else if len(renames) > 0 {
		for dn in defined_names {
			if dn.body_hi > dn.body_lo {
				body_s := string(wb_bytes[bom + dn.body_lo:bom + dn.body_hi])
				if rchg, _, rerr := rewrite_sheet_refs_in_expr(body_s, renames, nil, '!', &ebuf, allocator); rerr != nil {
					return nil, false, rerr
				} else if rchg {
					xml_splice_push_copy(&sl, bom + dn.body_lo, bom + dn.body_hi, ebuf[:]) or_return
				}
			}
		}
	}

	if len(adds) > 0 {
		if !has_sheets || (!sheets_self && sheets_close_lo < 0) {
			return nil, false, edit.refuse(.Invalid_Result, "malformed workbook.xml: missing sheets element")
		}
		clear(&ebuf)
		for ad in adds {
			max_sheet_id += 1
			append(&ebuf, ..transmute([]u8)string(`<sheet name="`)) or_return
			xml_append_attr_escaped(&ebuf, ad.name) or_return
			append(&ebuf, ..transmute([]u8)string(`" sheetId="`)) or_return
			nbuf: [24]u8
			nk := spell.put_u64(raw_data(nbuf[:]), max_sheet_id)
			append(&ebuf, ..nbuf[:nk]) or_return
			append(&ebuf, ..transmute([]u8)string(`" `)) or_return
			append(&ebuf, ..transmute([]u8)rel_id_attr) or_return
			append(&ebuf, ..transmute([]u8)string(`="`)) or_return
			append(&ebuf, ..transmute([]u8)ad.rid) or_return
			append(&ebuf, ..transmute([]u8)string(`"/>`)) or_return
		}
		xml_splice_insert_elem_tail(&sl, sheets_self, bom + sheets_open_hi, bom + sheets_close_lo, `</sheets>`, ebuf[:]) or_return
	}

	return xml_splice_apply(&sl, wb_bytes)
}

// Collects rows from a newly added worksheet handle in `ov` into `(headers, rows_patches)` ready for
// either XLSX or ODS encoding.
@(private = "file", require_results, optimization_mode = "favor_size")
collect_added_sheet_rows :: proc(
	ov: ^edit.Overlay,
	sheet_h: edit.Handle,
	no_header: bool,
	header_row: u16,
	str_pool: ^[dynamic]string,
	headers_out: ^[dynamic]string,
	rows_out: ^[dynamic][dynamic]Cell_Patch,
	has_formula_out: ^bool,
	allocator: runtime.Allocator,
) -> (err: edit.Error) {
	if edit.node_kind(ov, sheet_h) != .Array {
		return edit.refuse(.Root_Shape, "added worksheet value must be an array of rows")
	}
	order_err: edit.Error
	elems := edit.effective_elements(ov, sheet_h, allocator, &order_err) or_return
	defer delete(elems, allocator)
	if order_err != nil {
		return order_err
	}
	if len(elems) == 0 {
		return nil
	}

	base_row := max(u32(header_row), 1)
	if no_header {
		if u64(base_row - 1) + u64(len(elems)) > u64(MAX_SHEET_ROWS) {
			return edit.refuse(.Bad_Position, "added worksheet exceeds spreadsheet row limit")
		}
		for el, ri in elems {
			if rn, rok := edit.get_node(ov, el.handle); rok && len(rn.facts) > 0 {
				return edit.refuse(.Fact_No_Place, "fact edits are unsupported on spreadsheet rows")
			}
			if edit.node_kind(ov, el.handle) != .Array {
				return edit.refuse(.Wrong_Container, "headerless worksheet row must be an array")
			}
			r_order_err: edit.Error
			relems := edit.effective_elements(ov, el.handle, allocator, &r_order_err) or_return
			defer delete(relems, allocator)
			if r_order_err != nil {
				return r_order_err
			}
			if len(relems) > MAX_SHEET_COLS {
				return edit.refuse(.Bad_Position, "added worksheet exceeds spreadsheet column limit")
			}
			row_cells := make([dynamic]Cell_Patch, 0, len(relems), allocator)
			row_pushed := false
			defer if !row_pushed { delete(row_cells) }
			rnum := base_row + u32(ri)
			for cel, ci in relems {
				cp := extract_cell_patch(ov, cel.handle, rnum, u32(ci), true, str_pool, allocator) or_return
				if cp.formula_kind == .Set {
					has_formula_out^ = true
				}
				if cp.val.kind == .Clear && cp.formula_kind != .Set && cp.comment_kind != .Set {
					continue
				}
				append(&row_cells, cp) or_return
			}
			append(rows_out, row_cells) or_return
			row_pushed = true
		}
		return nil
	}

	// Headed mode: discover union of column headers in first-seen order.
	if u64(base_row) + u64(len(elems)) > u64(MAX_SHEET_ROWS) {
		return edit.refuse(.Bad_Position, "added worksheet exceeds spreadsheet row limit")
	}
	col_map := make(map[string]int, 16, allocator)
	defer delete(col_map)
	seen_col := make([dynamic]bool, allocator)
	defer delete(seen_col)

	for el, ri in elems {
		if rn, rok := edit.get_node(ov, el.handle); rok && len(rn.facts) > 0 {
			return edit.refuse(.Fact_No_Place, "fact edits are unsupported on spreadsheet rows")
		}
		if edit.node_kind(ov, el.handle) != .Object {
			return edit.refuse(.Wrong_Container, "headed worksheet row must be an object")
		}
		m_order_err: edit.Error
		members, owned_keys := edit.effective_members(ov, el.handle, allocator, &m_order_err) or_return
		defer edit.destroy_effective_members(members, owned_keys, allocator)
		if m_order_err != nil {
			return m_order_err
		}

		row_cells := make([dynamic]Cell_Patch, 0, len(members), allocator)
		row_pushed := false
		defer if !row_pushed { delete(row_cells) }
		clear(&seen_col)
		resize(&seen_col, len(headers_out^)) or_return
		rnum := base_row + 1 + u32(ri)
		for m in members {
			if xml_has_illegal_ctrl(m.key) {
				return edit.refuse(.Unspellable_Value, "column header contains illegal XML 1.0 control characters")
			}
			ci, ok := col_map[m.key]
			if !ok {
				if len(headers_out^) >= MAX_SHEET_COLS {
					return edit.refuse(.Bad_Position, "added worksheet exceeds spreadsheet column limit")
				}
				ci = len(headers_out^)
				hcp := strings.clone(m.key, allocator) or_return
				if _, aerr := append(headers_out, hcp); aerr != nil {
					delete(hcp, allocator)
					return aerr
				}
				reserve(&col_map, len(headers_out^)) or_return
				col_map[hcp] = ci
				append(&seen_col, false) or_return
			}
			if seen_col[ci] {
				return edit.refuse(.Bad_Name, "duplicate column in row")
			}
			seen_col[ci] = true
			cp := extract_cell_patch(ov, m.handle, rnum, u32(ci), true, str_pool, allocator) or_return
			if cp.formula_kind == .Set {
				has_formula_out^ = true
			}
			if cp.val.kind == .Clear && cp.formula_kind != .Set && cp.comment_kind != .Set {
				continue
			}
			append(&row_cells, cp) or_return
		}
		if len(row_cells) > 1 {
			base_sort.by(row_cells[:], proc(a, b: Cell_Patch) -> bool { return a.col < b.col })
		}
		append(rows_out, row_cells) or_return
		row_pushed = true
	}
	return nil
}

// Encodes a newly added worksheet from `ov` into standalone XLSX worksheet XML plus any comments.
@(private, require_results, optimization_mode = "favor_size")
encode_overlay_xlsx_sheet :: proc(
	ov: ^edit.Overlay,
	sheet_h: edit.Handle,
	no_header: bool,
	header_row: u16,
	styles: ^Xlsx_Styles,
	ss_patcher: ^Ss_Patcher,
	date_1904: bool,
	str_pool: ^[dynamic]string,
	comments_out: ^[dynamic]Xlsx_Write_Comment,
	allocator: runtime.Allocator,
) -> (xml_out: []u8, err: edit.Error) {
	headers := make([dynamic]string, allocator)
	defer {
		for h in headers { delete(h, allocator) }
		delete(headers)
	}
	rows := make([dynamic][dynamic]Cell_Patch, allocator)
	defer {
		for &r in rows { delete(r) }
		delete(rows)
	}
	has_formula := false
	collect_added_sheet_rows(ov, sheet_h, no_header, header_row, str_pool, &headers, &rows, &has_formula, allocator) or_return

	dst := make([dynamic]u8, 0, 1024, allocator)
	defer if err != nil { delete(dst) }
	cell_xml := make([dynamic]u8, allocator)
	defer delete(cell_xml)

	append(&dst, ..transmute([]u8)string(
		`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>`,
	)) or_return

	base_row := max(u32(header_row), 1)
	if !no_header && len(headers) > 0 {
		hbuf: [24]u8
		hk := spell.put_i64(raw_data(hbuf[:]), i64(base_row))
		append(&dst, ..transmute([]u8)string(`<row r="`)) or_return
		append(&dst, ..hbuf[:hk]) or_return
		append(&dst, ..transmute([]u8)string(`">`)) or_return
		for h, ci in headers {
			hcp := Cell_Patch{row_num = base_row, col = u32(ci), val_edited = true, val = {kind = .String, s = h}}
			_ = format_patched_cell(&cell_xml, u32(ci), base_row, hcp, nil, nil, false, -1, -1, false, styles, ss_patcher, date_1904) or_return
			append(&dst, ..cell_xml[:]) or_return
		}
		append(&dst, ..transmute([]u8)string(`</row>`)) or_return
	}

	for rcells, ri in rows {
		rnum := base_row + u32(ri) if no_header else base_row + 1 + u32(ri)
		rbuf: [24]u8
		rk := spell.put_i64(raw_data(rbuf[:]), i64(rnum))
		append(&dst, ..transmute([]u8)string(`<row r="`)) or_return
		append(&dst, ..rbuf[:rk]) or_return
		append(&dst, ..transmute([]u8)string(`">`)) or_return
		for ce in rcells {
			if ce.comment_kind == .Set {
				append(comments_out, Xlsx_Write_Comment{col = int(ce.col), row = int(rnum), text = ce.comment_text}) or_return
			}
			if !cell_inserts_ws(ce) {
				continue
			}
			_ = format_patched_cell(&cell_xml, ce.col, rnum, ce, nil, nil, false, -1, -1, false, styles, ss_patcher, date_1904) or_return
			append(&dst, ..cell_xml[:]) or_return
		}
		append(&dst, ..transmute([]u8)string(`</row>`)) or_return
	}

	append(&dst, ..transmute([]u8)string(`</sheetData></worksheet>`)) or_return
	return dst[:], nil
}

// Encodes a newly added worksheet from `ov` into an ODS `<table:table>...</table:table>` fragment.
@(private, require_results, optimization_mode = "favor_size")
encode_overlay_ods_table :: proc(
	dst: ^[dynamic]u8,
	ov: ^edit.Overlay,
	name: string,
	sheet_h: edit.Handle,
	no_header: bool,
	header_row: u16,
	str_pool: ^[dynamic]string,
	has_formula_out: ^bool,
	allocator: runtime.Allocator,
) -> (err: edit.Error) {
	headers := make([dynamic]string, allocator)
	defer {
		for h in headers { delete(h, allocator) }
		delete(headers)
	}
	rows := make([dynamic][dynamic]Cell_Patch, allocator)
	defer {
		for &r in rows { delete(r) }
		delete(rows)
	}
	collect_added_sheet_rows(ov, sheet_h, no_header, header_row, str_pool, &headers, &rows, has_formula_out, allocator) or_return

	append(dst, ..transmute([]u8)string(`<table:table table:name="`)) or_return
	xml_append_attr_escaped(dst, name) or_return
	append(dst, ..transmute([]u8)string(`">`)) or_return

	base_row := max(u32(header_row), 1)
	if base_row > 1 && ((!no_header && len(headers) > 0) || len(rows) > 0) {
		if base_row == 2 {
			append(dst, ..transmute([]u8)string(`<table:table-row/>`)) or_return
		} else {
			nbuf: [24]u8
			nk := spell.put_u64(raw_data(nbuf[:]), u64(base_row - 1))
			append(dst, ..transmute([]u8)string(`<table:table-row table:number-rows-repeated="`)) or_return
			append(dst, ..nbuf[:nk]) or_return
			append(dst, ..transmute([]u8)string(`"/>`)) or_return
		}
	}

	if !no_header && len(headers) > 0 {
		hcells := make([]Cell_Patch, len(headers), allocator) or_return
		defer delete(hcells, allocator)
		for h, ci in headers {
			hcells[ci] = Cell_Patch{row_num = base_row, col = u32(ci), val_edited = true, val = {kind = .String, s = h}}
		}
		ods_format_new_row(dst, hcells, allocator) or_return
	}
	for rcells in rows {
		ods_format_new_row(dst, rcells[:], allocator) or_return
	}
	append(dst, ..transmute([]u8)string(`</table:table>`)) or_return
	return nil
}

// Applies `--all-sheets` worksheet rename, delete, and add edits onto ODS `content.xml`.
@(private, require_results, optimization_mode = "favor_size")
ods_patch_workbook_tables :: proc(
	xml_bytes: []u8,
	ov: ^edit.Overlay,
	wb_edits: ^Workbook_Edits,
	no_header: bool,
	header_row: u16,
	str_pool: ^[dynamic]string,
	allocator: runtime.Allocator,
) -> (out: []u8, err: edit.Error) {
	if !workbook_edits_has_changes(wb_edits) {
		cp := slice.clone(xml_bytes, allocator) or_return
		return cp, nil
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, xml_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, edit.refuse(.Invalid_Result, "malformed ODS content.xml")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	sl: Xml_Splice_List
	xml_splice_init(&sl, allocator)
	defer xml_splice_destroy(&sl)
	ebuf := make([dynamic]u8, allocator)
	defer delete(ebuf)

	final_names := make(map[string]struct{}, 8, allocator)
	defer {
		for k in final_names { delete(k, allocator) }
		delete(final_names)
	}
	check_unique :: proc(seen: ^map[string]struct{}, name: string, alloc: runtime.Allocator) -> edit.Error {
		return check_unique_sheet_name(seen, name, false, alloc)
	}

	has_doc_root := false
	doc_self := false
	doc_open_hi := 0
	has_xmlns_of := false

	in_ss := false
	ss_depth := 0
	ss_self := false
	ss_open_hi := 0
	ss_close_lo := -1
	insert_before_lo := -1
	has_ss := false

	in_del_tbl := false
	del_tbl_depth := 0
	del_tbl_lo := 0
	in_named_exprs := false
	named_exprs_depth := 0
	in_del_ne := false
	del_ne_depth := 0
	del_ne_lo := 0
	surviving_count := 0
	rbuf := make([dynamic]u8, allocator)
	defer delete(rbuf)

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
			cur_d := xr.depth + (1 if tok.self_closing else 0)
			if !has_doc_root && cur_d == 1 && loc == "document-content" {
				has_doc_root = true
				doc_self = tok.self_closing
				doc_open_hi = tok.hi
				for a in xml_attrs(&xr) {
					if a.name == "xmlns:of" {
						has_xmlns_of = true
						break
					}
				}
			} else if !has_ss && loc == "spreadsheet" {
				has_ss = true
				ss_self = tok.self_closing
				ss_open_hi = tok.hi
				if !tok.self_closing {
					in_ss = true
					ss_depth = xr.depth
				}
			} else if in_ss && !in_del_tbl && cur_d == ss_depth + 1 &&
				(loc == "named-expressions" || loc == "database-ranges" ||
					loc == "data-pilot-tables" || loc == "consolidation" || loc == "dde-links") {
				if insert_before_lo < 0 { insert_before_lo = tok.lo }
				if loc == "named-expressions" && !tok.self_closing {
					in_named_exprs = true
					named_exprs_depth = xr.depth
				}
			} else if in_named_exprs && !in_del_ne && cur_d == named_exprs_depth + 1 &&
				(loc == "named-range" || loc == "named-expression") &&
				(len(wb_edits.renames) > 0 || len(wb_edits.deletes) > 0) {
				attrs := xml_attrs(&xr)
				drop_ne := false
				for a in attrs {
					al := xml_attr_local(a)
					if al != "cell-range-address" && al != "expression" && al != "base-cell-address" { continue }
					av, averr := xml_attr_value(a, &scratch)
					if averr != nil { continue }
					rchg, hits_del, rerr := rewrite_sheet_refs_in_expr(av, wb_edits.renames[:], wb_edits.deletes[:], '.', &rbuf, allocator)
					if rerr != nil { return nil, rerr }
					if hits_del {
						drop_ne = true
						break
					}
					if rchg {
						clear(&ebuf)
						xml_append_attr_escaped(&ebuf, string(rbuf[:])) or_return
						xml_splice_push_copy(&sl, bom + a.val_lo, bom + a.val_hi, ebuf[:]) or_return
					}
				}
				if drop_ne {
					if tok.self_closing {
						xml_splice_push(&sl, bom + tok.lo, bom + tok.hi) or_return
					} else {
						in_del_ne = true
						del_ne_depth = xr.depth
						del_ne_lo = tok.lo
					}
				}
			} else if in_ss && !in_del_tbl && cur_d == ss_depth + 1 && loc == "table" {
				attrs := xml_attrs(&xr)
				name_a: Xml_Attr
				has_name := false
				for a in attrs {
					if xml_attr_local(a) == "name" {
						name_a = a
						has_name = true
						break
					}
				}
				if !has_name {
					surviving_count += 1
					continue
				}
				tname, nerr := xml_attr_value(name_a, &scratch)
				if nerr != nil {
					return nil, edit.refuse(.Invalid_Result, "malformed ODS table name")
				}
				tname_copy := strings.clone(tname, allocator) or_return
				defer delete(tname_copy, allocator)

				is_del := false
				for d in wb_edits.deletes {
					if d.name == tname_copy {
						is_del = true
						break
					}
				}
				if is_del {
					if tok.self_closing {
						xml_splice_push(&sl, bom + tok.lo, bom + tok.hi) or_return
					} else {
						in_del_tbl = true
						del_tbl_depth = xr.depth
						del_tbl_lo = tok.lo
					}
					continue
				}

				surviving_count += 1
				renamed_to := ""
				for r in wb_edits.renames {
					if r.old_name == tname_copy {
						renamed_to = r.new_name
						break
					}
				}
				if len(renamed_to) > 0 {
					check_unique(&final_names, renamed_to, allocator) or_return
					clear(&ebuf)
					xml_append_attr_escaped(&ebuf, renamed_to) or_return
					xml_splice_push_copy(&sl, bom + name_a.val_lo, bom + name_a.val_hi, ebuf[:]) or_return
				} else {
					check_unique(&final_names, tname_copy, allocator) or_return
				}
			}
		case .End_Elem:
			if in_del_ne && xr.depth < del_ne_depth {
				xml_splice_push(&sl, bom + del_ne_lo, bom + tok.hi) or_return
				in_del_ne = false
			} else if in_named_exprs && xr.depth < named_exprs_depth {
				in_named_exprs = false
			} else if in_del_tbl && xr.depth < del_tbl_depth {
				xml_splice_push(&sl, bom + del_tbl_lo, bom + tok.hi) or_return
				in_del_tbl = false
			} else if in_ss && xr.depth < ss_depth {
				in_ss = false
				ss_close_lo = tok.lo
			}
		}
	}

	for ad in wb_edits.adds {
		check_unique(&final_names, ad.name, allocator) or_return
	}
	if surviving_count + len(wb_edits.adds) == 0 {
		return nil, edit.refuse(.Invalid_Result, "cannot delete all worksheets from workbook")
	}

	added_has_formula := false
	if len(wb_edits.adds) > 0 {
		if !has_ss || (!ss_self && ss_close_lo < 0) {
			return nil, edit.refuse(.Invalid_Result, "malformed ODS content.xml: missing office:spreadsheet")
		}
		clear(&ebuf)
		for ad in wb_edits.adds {
			encode_overlay_ods_table(&ebuf, ov, ad.name, ad.handle, no_header, header_row, str_pool, &added_has_formula, allocator) or_return
		}
		ins_off := insert_before_lo if insert_before_lo >= 0 else ss_close_lo
		xml_splice_insert_elem_tail(&sl, ss_self, bom + ss_open_hi, bom + ins_off, `</office:spreadsheet>`, ebuf[:]) or_return
	}

	if added_has_formula && has_doc_root && !has_xmlns_of && !doc_self {
		xml_splice_push(&sl, bom + doc_open_hi - 1, bom + doc_open_hi - 1, transmute([]u8)string(ODS_OF_NS_DECL)) or_return
	}

	return xml_splice_apply_or_clone(&sl, xml_bytes)
}
