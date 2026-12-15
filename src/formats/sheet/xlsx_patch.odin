package sheet

import "base:runtime"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Surgical OOXML byte-splice patchers for `.xlsx`/`.xlsm` worksheets, `sharedStrings.xml`,
// `workbook.xml` (`<calcPr>`), `workbook.xml.rels` (`calcChain` removal), `[Content_Types].xml`,
// `pivotCacheDefinition*.xml` (`refreshOnLoad="1"`), and `xl/tables/table*.xml` (`ref` expansion).

@(private)
Cell_Write_Kind :: enum u8 {
	Clear,
	Bool,
	Int,
	Float,
	String,
	Date,
}

@(private)
Cell_Write_Val :: struct {
	kind:      Cell_Write_Kind,
	b:         bool,
	i:         i64,
	f:         f64,
	s:         string,
	date_kind: tape.Date_Kind,
}

@(private)
Fact_Patch_Kind :: enum u8 {
	Keep,
	Set,
	Delete,
}

@(private)
Cell_Patch :: struct {
	row_num:      u32,
	col:          u32, // 0-based physical column index
	val_edited:   bool,
	val:          Cell_Write_Val,
	formula_kind: Fact_Patch_Kind,
	formula_text: string, // raw formula body without leading `=` or `of:`/`oooc:`
	comment_kind: Fact_Patch_Kind,
	comment_text: string,
}

@(private)
cell_touches_ws :: #force_inline proc "contextless" (ce: Cell_Patch) -> bool {
	return ce.val_edited || ce.formula_kind != .Keep
}

@(private)
cell_inserts_ws :: #force_inline proc "contextless" (ce: Cell_Patch) -> bool {
	return ce.formula_kind == .Set || (ce.val_edited && ce.val.kind != .Clear)
}

@(private)
Row_Append_Patch :: struct {
	row_num: u32,
	cells:   []Cell_Patch, // sorted ascending by col
}

@(private)
Sheet_Patch_Plan :: struct {
	name:                 string,
	target:               string,
	table_target:         string,
	is_table_slice:       bool,
	compact_deleted_rows: bool,
	table_col_lo:         u32,
	table_col_hi:         u32,
	formulas:             []tape.Sheet_Formula,
	merges:               []tape.Sheet_Merge,
	cell_edits:           [dynamic]Cell_Patch,
	deleted_rows:         [dynamic]u32,
	appended_rows:        [dynamic]Row_Append_Patch,
	table_new_rhi:        u32,
}

@(private, optimization_mode = "favor_size")
sheet_patch_plan_destroy :: proc(p: ^Sheet_Patch_Plan, allocator: runtime.Allocator) {
	delete(p.cell_edits)
	delete(p.deleted_rows)
	for ar in p.appended_rows {
		delete(ar.cells, allocator)
	}
	delete(p.appended_rows)
	p^ = {}
}

// Append-only `xl/sharedStrings.xml` patcher. Never re-indexes `[0 ..< orig_si_count)` and
// deduplicates only against existing plain-text `<si><t>` entries (never rich-text `<r>` / `<rPh>`).
@(private)
Ss_Patcher :: struct {
	src:              []u8,
	bom:              int,
	present:          bool,
	orig_si_count:    int,
	orig_count_attr:  int,
	has_count_attr:   bool,
	count_val_lo:     int,
	count_val_hi:     int,
	has_unique_attr:  bool,
	unique_val_lo:    int,
	unique_val_hi:    int,
	sst_self_closing: bool,
	sst_open_hi:      int,
	sst_close_lo:     int,
	added_refs:       int,
	plain_map:        map[string]int,
	new_map:          map[string]int,
	new_strings:      [dynamic]string,
	plain_keys:       [dynamic]string,
	allocator:        runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
ss_patcher_destroy :: proc(p: ^Ss_Patcher) {
	if p == nil {
		return
	}
	a := p.allocator
	delete(p.plain_map)
	delete(p.new_map)
	for s in p.new_strings {
		delete(s, a)
	}
	delete(p.new_strings)
	for s in p.plain_keys {
		delete(s, a)
	}
	delete(p.plain_keys)
	p^ = {}
}

@(private, require_results, optimization_mode = "favor_size")
ss_patcher_init :: proc(
	p: ^Ss_Patcher,
	xml_bytes: []u8,
	budget: tape.Budget,
	allocator: runtime.Allocator,
) -> (err: edit.Error) {
	p^ = {
		src         = xml_bytes,
		present     = true,
		plain_map   = make(map[string]int, 0, allocator),
		new_map     = make(map[string]int, 0, allocator),
		new_strings = make([dynamic]string, allocator),
		plain_keys  = make([dynamic]string, allocator),
		allocator   = allocator,
	}
	defer if err != nil {
		ss_patcher_destroy(p)
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, xml_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return edit.refuse(.Invalid_Result, "malformed sharedStrings.xml")
	}
	defer xml_reader_destroy(&xr)
	p.bom = xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	t_buf := make([dynamic]u8, allocator)
	defer delete(t_buf)
	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE

	saw_sst := false
	in_si := false
	si_depth := 0
	in_t := false
	t_depth := 0
	si_is_plain := true
	si_t_count := 0

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return edit.refuse(.Invalid_Result, "malformed sharedStrings.xml")
		}
		if tok.kind == .Eof {
			if !saw_sst {
				return edit.refuse(.Invalid_Result, "missing <sst> in sharedStrings.xml")
			}
			return nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if !saw_sst && xr.depth <= 1 && loc == "sst" {
				saw_sst = true
				p.sst_self_closing = tok.self_closing
				p.sst_open_hi = tok.hi
				for a in xml_attrs(&xr) {
					if a.name == "count" {
						p.has_count_attr = true
						p.count_val_lo = a.val_lo
						p.count_val_hi = a.val_hi
						if v, verr := xml_attr_value(a, &scratch); verr == nil {
							if cv, cok := parse_uint_range(v, 0, u64(max(int))); cok {
								p.orig_count_attr = int(cv)
							}
						}
					} else if a.name == "uniqueCount" {
						p.has_unique_attr = true
						p.unique_val_lo = a.val_lo
						p.unique_val_hi = a.val_hi
					}
				}
			} else if !in_si && loc == "si" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
				if tok.self_closing {
					idx := p.orig_si_count
					p.orig_si_count += 1
					if !("" in p.plain_map) {
						reserve(&p.plain_map, len(p.plain_map) + 1) or_return
						p.plain_map[""] = idx
					}
				} else {
					in_si = true
					si_depth = xr.depth
					in_t = false
					si_is_plain = true
					si_t_count = 0
					clear(&t_buf)
				}
			} else if in_si {
				if loc == "t" && (xr.depth + (1 if tok.self_closing else 0)) == si_depth + 1 {
					si_t_count += 1
					if si_t_count > 1 {
						si_is_plain = false
					}
					if !tok.self_closing {
						in_t = true
						t_depth = xr.depth
					}
				} else {
					// Any `<r>`, `<rPh>`, `<phoneticPr>`, or nested element marks rich/phonetic text.
					si_is_plain = false
				}
			}
		case .End_Elem:
			if in_si {
				if in_t && xr.depth < t_depth {
					in_t = false
				}
				if xr.depth < si_depth {
					in_si = false
					idx := p.orig_si_count
					p.orig_si_count += 1
					if si_is_plain && si_t_count <= 1 {
						s := string(t_buf[:])
						if !(s in p.plain_map) {
							cp := strings.clone(s, allocator) or_return
							if _, aerr := append(&p.plain_keys, cp); aerr != nil {
								delete(cp, allocator)
								return aerr
							}
							reserve(&p.plain_map, len(p.plain_map) + 1) or_return
							p.plain_map[cp] = idx
						}
					}
				}
			} else if saw_sst && xr.depth == 0 && xml_tok_local(tok) == "sst" {
				p.sst_close_lo = tok.lo
			}
		case .Text:
			if in_si && in_t && si_is_plain {
				if u64(len(t_buf)) + u64(len(tok.text)) > mem_limit {
					return tape.Exceeded{at = 0, kind = .Memory}
				}
				if uerr := xml_unescape_append(&t_buf, tok.text, tok.is_cdata, tok.has_amp); uerr != nil {
					if ae, is_ae := uerr.(runtime.Allocator_Error); is_ae {
						return ae
					}
					return edit.refuse(.Invalid_Result, "malformed text in sharedStrings.xml")
				}
			}
		}
	}
}

@(private, require_results, optimization_mode = "favor_size")
ss_patcher_intern :: proc(p: ^Ss_Patcher, text: string) -> (idx: int, err: runtime.Allocator_Error) {
	if existing, ok := p.plain_map[text]; ok {
		p.added_refs += 1
		return existing, nil
	}
	if existing, ok := p.new_map[text]; ok {
		p.added_refs += 1
		return existing, nil
	}
	idx = p.orig_si_count + len(p.new_strings)
	cp := strings.clone(text, p.allocator) or_return
	if _, aerr := append(&p.new_strings, cp); aerr != nil {
		delete(cp, p.allocator)
		return 0, aerr
	}
	reserve(&p.new_map, len(p.new_map) + 1) or_return
	p.new_map[cp] = idx
	p.added_refs += 1
	return idx, nil
}

@(private)
needs_xml_space_preserve :: #force_inline proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	first := s[0]
	last := s[len(s) - 1]
	if first == ' ' || first == '\t' || first == '\n' || first == '\r' ||
	   last == ' ' || last == '\t' || last == '\n' || last == '\r' {
		return true
	}
	for c in transmute([]u8)s {
		if c == '\n' || c == '\r' || c == '\t' {
			return true
		}
	}
	return false
}

// Clones `text` into `bufs` (freeing on error) and appends a splice `[lo, hi) -> copy`.
@(private, require_results, optimization_mode = "favor_size")
push_splice_copy :: proc(
	splices: ^[dynamic]edit.Splice,
	bufs: ^[dynamic][]u8,
	lo, hi: int,
	text: []u8,
	allocator: runtime.Allocator,
) -> runtime.Allocator_Error {
	cp: []u8
	if len(text) > 0 {
		cp = slice.clone(text, allocator) or_return
		if _, aerr := append(bufs, cp); aerr != nil {
			delete(cp, allocator)
			return aerr
		}
	}
	append(splices, edit.Splice{lo = u64(lo), hi = u64(hi), text = cp}) or_return
	return nil
}

@(private, require_results, optimization_mode = "favor_size")
ss_patcher_apply :: proc(p: ^Ss_Patcher, allocator: runtime.Allocator) -> (out: []u8, changed: bool, err: edit.Error) {
	if !p.present || (len(p.new_strings) == 0 && p.added_refs == 0) {
		return nil, false, nil
	}

	splices := make([dynamic]edit.Splice, allocator)
	defer delete(splices)
	bufs := make([dynamic][]u8, allocator)
	defer {
		for b in bufs { delete(b, allocator) }
		delete(bufs)
	}

	new_unique := p.orig_si_count + len(p.new_strings)
	if p.has_unique_attr {
		tmp: [32]u8
		k := spell.put_i64(raw_data(tmp[:]), i64(new_unique))
		push_splice_copy(&splices, &bufs, p.bom + p.unique_val_lo, p.bom + p.unique_val_hi, tmp[:k], allocator) or_return
	}
	if p.has_count_attr {
		new_count := max(p.orig_count_attr + p.added_refs, new_unique)
		tmp: [32]u8
		k := spell.put_i64(raw_data(tmp[:]), i64(new_count))
		push_splice_copy(&splices, &bufs, p.bom + p.count_val_lo, p.bom + p.count_val_hi, tmp[:k], allocator) or_return
	}

	if len(p.new_strings) > 0 {
		ins := make([dynamic]u8, allocator)
		defer delete(ins)
		if p.sst_self_closing {
			append(&ins, '>') or_return
		}
		for s in p.new_strings {
			if needs_xml_space_preserve(s) {
				append(&ins, ..transmute([]u8)string(`<si><t xml:space="preserve">`)) or_return
			} else {
				append(&ins, ..transmute([]u8)string(`<si><t>`)) or_return
			}
			xml_append_escaped(&ins, s) or_return
			append(&ins, ..transmute([]u8)string(`</t></si>`)) or_return
		}
		if p.sst_self_closing {
			append(&ins, ..transmute([]u8)string(`</sst>`)) or_return
			push_splice_copy(&splices, &bufs, p.bom + p.sst_open_hi - 2, p.bom + p.sst_open_hi, ins[:], allocator) or_return
		} else {
			push_splice_copy(&splices, &bufs, p.bom + p.sst_close_lo, p.bom + p.sst_close_lo, ins[:], allocator) or_return
		}
	}

	if len(splices) == 0 {
		return nil, false, nil
	}
	patched, recs, rew := edit.apply_splices(p.src, splices[:], allocator) or_return
	delete(recs, allocator)
	delete(rew, allocator)
	return patched, true, nil
}

@(private, optimization_mode = "favor_size")
format_a1_ref :: proc "contextless" (col: u32, row_num: u32, buf: ^[32]u8) -> string {
	letters := col_index_to_letters(int(col), buf[:8])
	k := len(letters)
	k += spell.put_i64(raw_data(buf[k:]), i64(row_num))
	return string(buf[:k])
}

@(private, optimization_mode = "favor_size")
format_f64_for_xlsx :: proc "contextless" (v: f64, buf: ^[48]u8) -> (string, bool) {
	if v >= -9007199254740992.0 && v <= 9007199254740992.0 && v == f64(i64(v)) {
		k := spell.put_i64(raw_data(buf[:]), i64(v))
		return string(buf[:k]), true
	}
	return spell.float64_text(v, buf[:])
}

// Strict compatibility check between an `xl/styles.xml` date xf kind and a written `tape.Date_Kind`.
// Never accepts `.Elapsed`; `.Local_Time` requires `.Time`; `.Local_Datetime`/`.Datetime` accepts `.Date`
// only when the serial has zero fractional time (midnight).
@(private = "file", optimization_mode = "favor_size")
date_style_matches :: proc "contextless" (xf_kind: Xlsx_Date_Kind, dk: tape.Date_Kind, serial: f64) -> bool {
	switch dk {
	case .Local_Time:
		return xf_kind == .Time
	case .Local_Date:
		return xf_kind == .Date || xf_kind == .DateTime
	case .Local_Datetime, .Datetime:
		return xf_kind == .DateTime || (xf_kind == .Date && serial == f64(i64(serial)))
	case .None:
		return false
	}
	return false
}

// Formats a replacement `<c ...>...</c>` (or empty slice when clearing an unstyled cell unless `preserve_slot`).
// Returns `used_date_style` (>= 0 when serialized as a numeric Excel date serial using that `s` index, else -1).
@(private, require_results, optimization_mode = "favor_size")
format_patched_cell :: proc(
	dst: ^[dynamic]u8,
	col: u32,
	row_num: u32,
	ce: Cell_Patch,
	kept_attrs_no_t: []u8,
	kept_attrs_no_t_no_s: []u8,
	has_existing_r: bool,
	existing_style: int,
	above_date_style: int,
	preserve_slot: bool,
	styles: ^Xlsx_Styles,
	ss_patcher: ^Ss_Patcher,
	date_1904: bool,
) -> (used_date_style: int, err: edit.Error) {
	clear(dst)
	used_date_style = -1
	val := ce.val
	has_formula := ce.formula_kind == .Set
	emit_cached := has_formula && ce.val_edited && val.kind != .Clear

	if !has_formula && val.kind == .Clear {
		if existing_style < 0 && !preserve_slot {
			return -1, nil
		}
		append(dst, ..transmute([]u8)string(`<c`)) or_return
		if !has_existing_r {
			rbuf: [32]u8
			append(dst, ..transmute([]u8)string(` r="`)) or_return
			append(dst, ..transmute([]u8)format_a1_ref(col, row_num, &rbuf)) or_return
			append(dst, '"') or_return
		}
		append(dst, ..kept_attrs_no_t) or_return
		append(dst, ..transmute([]u8)string(`/>`)) or_return
		return -1, nil
	}

	// Determine date serialization strategy (Locked Default #5):
	// 1. Existing compatible date `s="..."` -> numeric serial keeping `s`.
	// 2. Unstyled/non-date with compatible date `s="..."` directly above -> inherit `s` and write numeric serial.
	// 3. Otherwise -> OOXML ISO-8601 `t="d"` so `xl/styles.xml` stays 100% untouched.
	date_as_serial := false
	date_serial_val := f64(0)
	inherit_style := -1
	if (!has_formula || emit_cached) && val.kind == .Date && styles != nil {
		if ser, ok := excel_serial_from_iso(val.s, val.date_kind, date_1904); ok {
			in_range := (ser >= 0 && ser < 1.0) if val.date_kind == .Local_Time else (ser >= (0.0 if date_1904 else 1.0) && ser < 2958466.0)
			if in_range {
				existing_ok := existing_style >= 0 && existing_style < len(styles.xf_kinds) && date_style_matches(styles.xf_kinds[existing_style], val.date_kind, ser)
				if existing_ok {
					date_as_serial = true
					date_serial_val = ser
					used_date_style = existing_style
				} else if above_date_style >= 0 && above_date_style < len(styles.xf_kinds) && date_style_matches(styles.xf_kinds[above_date_style], val.date_kind, ser) {
					date_as_serial = true
					date_serial_val = ser
					inherit_style = above_date_style
					used_date_style = above_date_style
				}
			}
		}
	}

	append(dst, ..transmute([]u8)string(`<c`)) or_return
	if !has_existing_r {
		rbuf: [32]u8
		append(dst, ..transmute([]u8)string(` r="`)) or_return
		append(dst, ..transmute([]u8)format_a1_ref(col, row_num, &rbuf)) or_return
		append(dst, '"') or_return
	}
	if inherit_style >= 0 {
		append(dst, ..kept_attrs_no_t_no_s) or_return
		sbuf: [24]u8
		sn := spell.put_i64(raw_data(sbuf[:]), i64(inherit_style))
		append(dst, ..transmute([]u8)string(` s="`)) or_return
		append(dst, ..sbuf[:sn]) or_return
		append(dst, '"') or_return
	} else {
		append(dst, ..kept_attrs_no_t) or_return
	}

	if has_formula {
		if !emit_cached {
			// Formula-only set: strip stale `t="..."` and `<v>` so Excel recalculates on open.
			append(dst, ..transmute([]u8)string(`><f>`)) or_return
			xml_append_escaped(dst, ce.formula_text) or_return
			append(dst, ..transmute([]u8)string(`</f></c>`)) or_return
			return -1, nil
		}
		// Value + formula set together: emit `<f>` + cached `<v>` (using `t="str"` for strings).
		switch val.kind {
		case .Clear:
			append(dst, ..transmute([]u8)string(`><f>`)) or_return
			xml_append_escaped(dst, ce.formula_text) or_return
			append(dst, ..transmute([]u8)string(`</f></c>`)) or_return
		case .Int:
			nbuf: [32]u8
			nk := spell.put_i64(raw_data(nbuf[:]), val.i)
			append(dst, ..transmute([]u8)string(`><f>`)) or_return
			xml_append_escaped(dst, ce.formula_text) or_return
			append(dst, ..transmute([]u8)string(`</f><v>`)) or_return
			append(dst, ..nbuf[:nk]) or_return
			append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		case .Float:
			nbuf: [48]u8
			ns, nok := format_f64_for_xlsx(val.f, &nbuf)
			if !nok {
				return -1, edit.refuse(.Unspellable_Value, "non-finite float cannot be written to Excel")
			}
			append(dst, ..transmute([]u8)string(`><f>`)) or_return
			xml_append_escaped(dst, ce.formula_text) or_return
			append(dst, ..transmute([]u8)string(`</f><v>`)) or_return
			append(dst, ..transmute([]u8)ns) or_return
			append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		case .Bool:
			append(dst, ..transmute([]u8)string(` t="b"><f>`)) or_return
			xml_append_escaped(dst, ce.formula_text) or_return
			append(dst, ..transmute([]u8)string(`</f><v>`)) or_return
			append(dst, '1' if val.b else '0') or_return
			append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		case .String:
			append(dst, ..transmute([]u8)string(` t="str"><f>`)) or_return
			xml_append_escaped(dst, ce.formula_text) or_return
			append(dst, ..transmute([]u8)string(`</f><v>`)) or_return
			xml_append_escaped(dst, val.s) or_return
			append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		case .Date:
			if date_as_serial {
				nbuf: [48]u8
				ns, nok := format_f64_for_xlsx(date_serial_val, &nbuf)
				if !nok {
					return -1, edit.refuse(.Unspellable_Value, "date serial out of range")
				}
				append(dst, ..transmute([]u8)string(`><f>`)) or_return
				xml_append_escaped(dst, ce.formula_text) or_return
				append(dst, ..transmute([]u8)string(`</f><v>`)) or_return
				append(dst, ..transmute([]u8)ns) or_return
				append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
			} else {
				append(dst, ..transmute([]u8)string(` t="d"><f>`)) or_return
				xml_append_escaped(dst, ce.formula_text) or_return
				append(dst, ..transmute([]u8)string(`</f><v>`)) or_return
				xml_append_escaped(dst, val.s) or_return
				append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
			}
		}
		return used_date_style, nil
	}

	switch val.kind {
	case .Clear:
	case .Int:
		nbuf: [32]u8
		nk := spell.put_i64(raw_data(nbuf[:]), val.i)
		append(dst, ..transmute([]u8)string(`><v>`)) or_return
		append(dst, ..nbuf[:nk]) or_return
		append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
	case .Float:
		nbuf: [48]u8
		ns, nok := format_f64_for_xlsx(val.f, &nbuf)
		if !nok {
			return -1, edit.refuse(.Unspellable_Value, "non-finite float cannot be written to Excel")
		}
		append(dst, ..transmute([]u8)string(`><v>`)) or_return
		append(dst, ..transmute([]u8)ns) or_return
		append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
	case .Bool:
		append(dst, ..transmute([]u8)string(` t="b"><v>`)) or_return
		append(dst, '1' if val.b else '0') or_return
		append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
	case .String:
		if ss_patcher != nil && ss_patcher.present {
			idx := ss_patcher_intern(ss_patcher, val.s) or_return
			ibuf: [24]u8
			ik := spell.put_i64(raw_data(ibuf[:]), i64(idx))
			append(dst, ..transmute([]u8)string(` t="s"><v>`)) or_return
			append(dst, ..ibuf[:ik]) or_return
			append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		} else {
			if needs_xml_space_preserve(val.s) {
				append(dst, ..transmute([]u8)string(` t="inlineStr"><is><t xml:space="preserve">`)) or_return
			} else {
				append(dst, ..transmute([]u8)string(` t="inlineStr"><is><t>`)) or_return
			}
			xml_append_escaped(dst, val.s) or_return
			append(dst, ..transmute([]u8)string(`</t></is></c>`)) or_return
		}
	case .Date:
		if date_as_serial {
			nbuf: [48]u8
			ns, nok := format_f64_for_xlsx(date_serial_val, &nbuf)
			if !nok {
				return -1, edit.refuse(.Unspellable_Value, "date serial out of range")
			}
			append(dst, ..transmute([]u8)string(`><v>`)) or_return
			append(dst, ..transmute([]u8)ns) or_return
			append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		} else {
			append(dst, ..transmute([]u8)string(` t="d"><v>`)) or_return
			xml_append_escaped(dst, val.s) or_return
			append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		}
	}
	return used_date_style, nil
}

@(private = "file")
Ws_Cell_Scan :: struct {
	col:            u32,
	open_lo:        int,
	close_hi:       int,
	style:          int,
	has_r:          bool,
	has_value:      bool,
	has_formula:    bool,
	kept_no_t:      []u8,
	kept_no_t_no_s: []u8,
}

@(private = "file")
Ws_Row_Scan :: struct {
	row_num:      u32,
	open_lo:      int,
	open_hi:      int,
	end_tag_lo:   int, // offset of `</row>` (0 if self_closing)
	close_hi:     int, // offset right after `</row>` or `/>`
	self_closing: bool,
	has_r:        bool,
	hidden:       bool,
	has_spans:    bool,
	spans_lo:     int, // includes leading whitespace before `spans="..."`
	spans_hi:     int,
	cells:        [dynamic]Ws_Cell_Scan,
}

// Surgically patches a single worksheet XML (`xl/worksheets/sheetN.xml`) using `edit.apply_splices`,
// leaving every untargeted row, cell, style, comment ref, chart, drawing, and namespace byte-identical.
@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_worksheet_xml :: proc(
	ws_bytes: []u8,
	plan: ^Sheet_Patch_Plan,
	styles: ^Xlsx_Styles,
	ss_patcher: ^Ss_Patcher,
	date_1904: bool,
	allocator: runtime.Allocator,
) -> (out: []u8, err: edit.Error) {
	if len(plan.cell_edits) == 0 && len(plan.deleted_rows) == 0 && len(plan.appended_rows) == 0 {
		cp := slice.clone(ws_bytes, allocator) or_return
		return cp, nil
	}

	// Sort cell edits by (row_num, col), deleted_rows ascending, appended_rows ascending.
	if len(plan.cell_edits) > 1 {
		base_sort.by(plan.cell_edits[:], proc(a, b: Cell_Patch) -> bool {
			return a.row_num < b.row_num || (a.row_num == b.row_num && a.col < b.col)
		})
	}
	if len(plan.deleted_rows) > 1 {
		base_sort.ordered(plan.deleted_rows[:])
	}
	if len(plan.appended_rows) > 1 {
		base_sort.by(plan.appended_rows[:], proc(a, b: Row_Append_Patch) -> bool {
			return a.row_num < b.row_num
		})
	}

	// Build sets of touched/deleted/appended row numbers so we retain cell details for edited,
	// appended-into, and `r`-less rows.
	edited_rows := make(map[u32]struct{}, len(plan.cell_edits), allocator)
	defer delete(edited_rows)
	for ce in plan.cell_edits {
		if !cell_touches_ws(ce) {
			continue
		}
		reserve(&edited_rows, len(edited_rows) + 1) or_return
		edited_rows[ce.row_num] = {}
	}
	if len(edited_rows) == 0 && len(plan.deleted_rows) == 0 && len(plan.appended_rows) == 0 {
		cp := slice.clone(ws_bytes, allocator) or_return
		return cp, nil
	}
	del_rows_set := make(map[u32]struct{}, len(plan.deleted_rows), allocator)
	defer delete(del_rows_set)
	for dr in plan.deleted_rows {
		reserve(&del_rows_set, len(del_rows_set) + 1) or_return
		del_rows_set[dr] = {}
	}
	appended_rows_set := make(map[u32]struct{}, len(plan.appended_rows), allocator)
	defer delete(appended_rows_set)
	for ar in plan.appended_rows {
		reserve(&appended_rows_set, len(appended_rows_set) + 1) or_return
		appended_rows_set[ar.row_num] = {}
	}
	// Track which rows need above-row date styles (`row_num - 1`).
	need_above_row := make(map[u32]struct{}, 0, allocator)
	defer delete(need_above_row)
	for ce in plan.cell_edits {
		if !cell_touches_ws(ce) {
			continue
		}
		if ce.val.kind == .Date && ce.row_num > 1 && (ce.val_edited || ce.formula_kind == .Delete) {
			reserve(&need_above_row, len(need_above_row) + 1) or_return
			need_above_row[ce.row_num - 1] = {}
		}
	}
	for ar in plan.appended_rows {
		for ac in ar.cells {
			if ac.val.kind == .Date && ar.row_num > 1 && (ac.val_edited || ac.formula_kind == .Delete) {
				reserve(&need_above_row, len(need_above_row) + 1) or_return
				need_above_row[ar.row_num - 1] = {}
				break
			}
		}
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, ws_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, edit.refuse(.Invalid_Result, "malformed worksheet XML")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom
	body := xr.src

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)

	// Recorded `<dimension>` bounds/spans.
	has_dim := false
	dim_val_lo, dim_val_hi := 0, 0
	dim_clo, dim_chi := 0, 0
	dim_rlo, dim_rhi := u32(0), u32(0)

	// `<sheetData>` bounds.
	saw_sd := false
	sd_self_closing := false
	sd_open_hi := 0
	sd_close_lo := 0
	in_sd := false
	sd_depth := 0

	// All `<row>` positions (needed for sparse-row insertion + deleting + updating).
	rows := make([dynamic]Ws_Row_Scan, allocator)
	defer {
		for &rs in rows {
			for cs in rs.cells {
				delete(cs.kept_no_t, allocator)
				delete(cs.kept_no_t_no_s, allocator)
			}
			delete(rs.cells)
		}
		delete(rows)
	}

	// Date styles recorded on specific rows (`(row_num << 16) | col -> style_idx`).
	date_styles_at := make(map[u64]int, 0, allocator)
	defer delete(date_styles_at)

	in_row := false
	row_depth := 0
	cur_row_idx := -1
	cur_row_capture := false
	cur_row_want_date_s := false
	cur_row_has_r := false
	next_row_num := u64(1)

	in_cell := false
	cell_depth := 0
	cur_cell_idx := -1
	in_cell_val := false
	cell_val_depth := 0
	next_col := 0

	attr_buf1 := make([dynamic]u8, allocator)
	defer delete(attr_buf1)
	attr_buf2 := make([dynamic]u8, allocator)
	defer delete(attr_buf2)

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
			if !in_sd {
				if loc == "dimension" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
					if ref_a, has_r := xml_find_attr(xml_attrs(&xr), "ref"); has_r {
						if rv, verr := xml_attr_value(ref_a, &scratch); verr == nil {
							_, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(rv)
							if rok && !has_sh {
								has_dim = true
								dim_val_lo = ref_a.val_lo
								dim_val_hi = ref_a.val_hi
								dim_clo, dim_chi = clo, chi
								dim_rlo, dim_rhi = rlo, rhi
							}
						}
					}
				} else if loc == "sheetData" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
					saw_sd = true
					sd_self_closing = tok.self_closing
					sd_open_hi = tok.hi
					if !tok.self_closing {
						in_sd = true
						sd_depth = xr.depth
					}
				}
				continue
			}

			if !in_row {
				cur_d := xr.depth + (1 if tok.self_closing else 0)
				if loc == "row" && cur_d == sd_depth + 1 {
					rnum := next_row_num
					r_has_r := false
					r_hidden := false
					has_spans := false
					spans_lo, spans_hi := 0, 0
					for a in xml_attrs(&xr) {
						if a.name == "r" {
							if rv, verr := xml_attr_value(a, &scratch); verr == nil {
								if parsed, pok := parse_uint_range(rv, 1, u64(MAX_SHEET_ROWS)); pok {
									rnum = parsed
									r_has_r = true
								}
							}
						} else if a.name == "hidden" {
							if hv, verr := xml_attr_value(a, &scratch); verr == nil {
								r_hidden = xml_bool_true(hv)
							}
						} else if a.name == "spans" {
							has_spans = true
							spans_lo = a.lo
							for spans_lo > tok.lo && (body[spans_lo - 1] == ' ' || body[spans_lo - 1] == '\t') {
								spans_lo -= 1
							}
							spans_hi = a.hi
						}
					}
					next_row_num = rnum + 1
					r_u32 := u32(min(rnum, u64(MAX_SHEET_ROWS)))
					_, is_ed := edited_rows[r_u32]
					_, is_app := appended_rows_set[r_u32]
					_, want_ds := need_above_row[r_u32]
					capture_cells := is_ed || is_app || !r_has_r

					rs := Ws_Row_Scan{
						row_num      = r_u32,
						open_lo      = tok.lo,
						open_hi      = tok.hi,
						close_hi     = tok.hi,
						self_closing = tok.self_closing,
						has_r        = r_has_r,
						hidden       = r_hidden,
						has_spans    = has_spans,
						spans_lo     = spans_lo,
						spans_hi     = spans_hi,
					}
					if capture_cells {
						rs.cells = make([dynamic]Ws_Cell_Scan, allocator)
					}
					append(&rows, rs) or_return
					if !tok.self_closing {
						in_row = true
						row_depth = xr.depth
						cur_row_idx = len(rows) - 1
						cur_row_capture = capture_cells
						cur_row_want_date_s = want_ds
						cur_row_has_r = r_has_r
						next_col = 0
					}
				}
				continue
			}

			if !in_cell {
				cur_d := xr.depth + (1 if tok.self_closing else 0)
				if loc == "c" && cur_d == row_depth + 1 {
					col := next_col
					cstyle := -1
					has_r := false
					attrs := xml_attrs(&xr)
					for a in attrs {
						if a.name == "r" {
							if rv, verr := xml_attr_value(a, &scratch); verr == nil {
								if pc, pr, rok := parse_cell_ref(rv); rok {
									col = pc
									has_r = true
									if !cur_row_has_r && pr <= u64(MAX_SHEET_ROWS) && u32(pr) > rows[cur_row_idx].row_num {
										rows[cur_row_idx].row_num = u32(pr)
										next_row_num = pr + 1
									}
								}
							}
						} else if a.name == "s" {
							if sv, verr := xml_attr_value(a, &scratch); verr == nil {
								if parsed, pok := parse_uint_range(sv, 0, u64(max(int))); pok {
									cstyle = int(parsed)
								}
							}
						}
					}
					next_col = col + 1
					if cur_row_has_r && cur_row_want_date_s && cstyle >= 0 && styles != nil && cstyle < len(styles.xf_kinds) && styles.xf_kinds[cstyle] != .None {
						key := (u64(rows[cur_row_idx].row_num) << 16) | u64(col)
						reserve(&date_styles_at, len(date_styles_at) + 1) or_return
						date_styles_at[key] = cstyle
					}
					if cur_row_capture {
						clear(&attr_buf1)
						clear(&attr_buf2)
						for a in attrs {
							if a.name == "t" {
								continue
							}
							append(&attr_buf1, ' ') or_return
							append(&attr_buf1, ..body[a.lo:a.hi]) or_return
							if a.name != "s" {
								append(&attr_buf2, ' ') or_return
								append(&attr_buf2, ..body[a.lo:a.hi]) or_return
							}
						}
						k1 := slice.clone(attr_buf1[:], allocator) or_return
						k2, k2err := slice.clone(attr_buf2[:], allocator)
						if k2err != nil {
							delete(k1, allocator)
							return nil, k2err
						}
						if rows[cur_row_idx].cells.allocator.procedure == nil {
							rows[cur_row_idx].cells = make([dynamic]Ws_Cell_Scan, allocator)
						}
						if _, aerr := append(&rows[cur_row_idx].cells, Ws_Cell_Scan{
							col            = u32(col),
							open_lo        = tok.lo,
							close_hi       = tok.hi,
							style          = cstyle,
							has_r          = has_r,
							kept_no_t      = k1,
							kept_no_t_no_s = k2,
						}); aerr != nil {
							delete(k1, allocator)
							delete(k2, allocator)
							return nil, aerr
						}
						if !tok.self_closing {
							in_cell = true
							cell_depth = xr.depth
							cur_cell_idx = len(rows[cur_row_idx].cells) - 1
							in_cell_val = false
						}
					} else if !tok.self_closing {
						in_cell = true
						cell_depth = xr.depth
						cur_cell_idx = -1
						in_cell_val = false
					}
				}
			} else if cur_cell_idx >= 0 && cur_row_idx >= 0 {
				cur_d := xr.depth + (1 if tok.self_closing else 0)
				if cur_d == cell_depth + 1 {
					if loc == "f" {
						rows[cur_row_idx].cells[cur_cell_idx].has_formula = true
					} else if (loc == "v" || loc == "is") && !tok.self_closing {
						in_cell_val = true
						cell_val_depth = xr.depth
					}
				}
			}

		case .Text:
			if in_cell && in_cell_val && cur_cell_idx >= 0 && cur_row_idx >= 0 && len(tok.text) > 0 {
				rows[cur_row_idx].cells[cur_cell_idx].has_value = true
			}

		case .End_Elem:
			if in_cell {
				if in_cell_val && xr.depth < cell_val_depth {
					in_cell_val = false
				}
				if xr.depth < cell_depth {
					if cur_cell_idx >= 0 && cur_row_idx >= 0 {
						rows[cur_row_idx].cells[cur_cell_idx].close_hi = tok.hi
					}
					in_cell = false
					cur_cell_idx = -1
					in_cell_val = false
				}
			} else if in_row && xr.depth < row_depth {
				if cur_row_idx >= 0 {
					rs := &rows[cur_row_idx]
					rs.end_tag_lo = tok.lo
					rs.close_hi = tok.hi
					// For `r`-less `<row>`, `row_num` may have resolved mid-row from a `<c r="...">`:
					// record date styles now and discard buffered cell copies if the row is untouched.
					if !cur_row_has_r {
						if _, want_ds := need_above_row[rs.row_num]; want_ds && styles != nil {
							for cs in rs.cells {
								if cs.style >= 0 && cs.style < len(styles.xf_kinds) && styles.xf_kinds[cs.style] != .None {
									key := (u64(rs.row_num) << 16) | u64(cs.col)
									reserve(&date_styles_at, len(date_styles_at) + 1) or_return
									date_styles_at[key] = cs.style
								}
							}
						}
						_, keep_ed := edited_rows[rs.row_num]
						_, keep_app := appended_rows_set[rs.row_num]
						if !keep_ed && !keep_app {
							for cs in rs.cells {
								delete(cs.kept_no_t, allocator)
								delete(cs.kept_no_t_no_s, allocator)
							}
							delete(rs.cells)
							rs.cells = nil
						}
					}
				}
				in_row = false
				cur_row_idx = -1
				cur_row_capture = false
				cur_row_want_date_s = false
			} else if in_sd && xr.depth < sd_depth {
				sd_close_lo = tok.lo
				in_sd = false
			}
		}
	}

	if !saw_sd {
		return nil, edit.refuse(.Invalid_Result, "worksheet missing <sheetData>")
	}

	// Build splices.
	splices := make([dynamic]edit.Splice, allocator)
	defer delete(splices)
	bufs := make([dynamic][]u8, allocator)
	defer {
		for b in bufs { delete(b, allocator) }
		delete(bufs)
	}
	cell_xml := make([dynamic]u8, allocator)
	defer delete(cell_xml)
	group_xml := make([dynamic]u8, allocator)
	defer delete(group_xml)

	// Track dimension expansion.
	dim_dirty := false
	new_clo, new_chi := dim_clo, dim_chi
	new_rlo, new_rhi := dim_rlo, dim_rhi
	note_dim :: proc(has_dim: bool, dirty: ^bool, clo, chi: ^int, rlo, rhi: ^u32, c: u32, r: u32) {
		if !has_dim { return }
		if int(c) < clo^ { clo^ = int(c); dirty^ = true }
		if int(c) > chi^ { chi^ = int(c); dirty^ = true }
		if r < rlo^ { rlo^ = r; dirty^ = true }
		if r > rhi^ { rhi^ = r; dirty^ = true }
	}

	// Map existing rows by row_num.
	row_by_num := make(map[u32]int, len(rows), allocator)
	defer delete(row_by_num)
	for rs, ri in rows {
		row_by_num[rs.row_num] = ri
	}

	// 1. Deleted trailing rows (skip rows that are directly replaced by an appended row at the same row_num).
	min_deleted_idx := len(rows)
	for dr in plan.deleted_rows {
		if ri, ok := row_by_num[dr]; ok {
			if ri < min_deleted_idx {
				min_deleted_idx = ri
			}
			if !(dr in appended_rows_set) {
				rs := &rows[ri]
				append(&splices, edit.Splice{
					lo = u64(bom + rs.open_lo),
					hi = u64(bom + rs.close_hi),
				}) or_return
			}
		}
	}
	// If any surviving `<row>` after a deleted row lacks explicit `r="..."`, splice `r="N"` onto it
	// so deleting an earlier row cannot shift its implicit OOXML row number upward.
	if min_deleted_idx < len(rows) {
		for ri in min_deleted_idx + 1 ..< len(rows) {
			rs := &rows[ri]
			if rs.has_r || (rs.row_num in del_rows_set) {
				continue
			}
			// Find end of `<row` tag name (`<row`, `<x:row`, etc.) to insert ` r="N"`.
			tag_end := rs.open_lo + 1
			for tag_end < rs.open_hi && body[tag_end] != ' ' && body[tag_end] != '\t' && body[tag_end] != '\r' && body[tag_end] != '\n' && body[tag_end] != '>' && body[tag_end] != '/' {
				tag_end += 1
			}
			clear(&group_xml)
			rbuf: [24]u8
			rk := spell.put_i64(raw_data(rbuf[:]), i64(rs.row_num))
			append(&group_xml, ..transmute([]u8)string(` r="`)) or_return
			append(&group_xml, ..rbuf[:rk]) or_return
			append(&group_xml, '"') or_return
			push_splice_copy(&splices, &bufs, bom + tag_end, bom + tag_end, group_xml[:], allocator) or_return
		}
	}

	// Shared helper: apply `edits_for_row` onto an existing `Ws_Row_Scan` (used for both cell edits and
	// appended rows merging into an existing empty/styled or sibling-column `<row r="N">`).
	patch_existing_row :: proc(
		rs: ^Ws_Row_Scan,
		rnum: u32,
		edits_for_row: []Cell_Patch,
		bom: int,
		styles: ^Xlsx_Styles,
		ss_patcher: ^Ss_Patcher,
		date_1904: bool,
		date_styles_at: ^map[u64]int,
		has_dim: bool,
		dim_dirty: ^bool,
		new_clo, new_chi: ^int,
		new_rlo, new_rhi: ^u32,
		splices: ^[dynamic]edit.Splice,
		bufs: ^[dynamic][]u8,
		cell_xml: ^[dynamic]u8,
		group_xml: ^[dynamic]u8,
		allocator: runtime.Allocator,
	) -> edit.Error {
		note_d :: proc(has_dim: bool, dirty: ^bool, clo, chi: ^int, rlo, rhi: ^u32, c: u32, r: u32) {
			if !has_dim { return }
			if int(c) < clo^ { clo^ = int(c); dirty^ = true }
			if int(c) > chi^ { chi^ = int(c); dirty^ = true }
			if r < rlo^ { rlo^ = r; dirty^ = true }
			if r > rhi^ { rhi^ = r; dirty^ = true }
		}

		if rs.self_closing {
			clear(group_xml)
			append(group_xml, '>') or_return
			any_written := false
			for ce in edits_for_row {
				if !cell_inserts_ws(ce) { continue }
				above_s := -1
				if ce.val.kind == .Date && rnum > 1 {
					if as_v, ok_as := date_styles_at^[(u64(rnum - 1) << 16) | u64(ce.col)]; ok_as {
						above_s = as_v
					}
				}
				used_s := format_patched_cell(cell_xml, ce.col, rnum, ce, nil, nil, false, -1, above_s, false, styles, ss_patcher, date_1904) or_return
				if used_s >= 0 {
					reserve(date_styles_at, len(date_styles_at^) + 1) or_return
					date_styles_at^[(u64(rnum) << 16) | u64(ce.col)] = used_s
				}
				append(group_xml, ..cell_xml[:]) or_return
				note_d(has_dim, dim_dirty, new_clo, new_chi, new_rlo, new_rhi, ce.col, rnum)
				any_written = true
			}
			if any_written {
				append(group_xml, ..transmute([]u8)string(`</row>`)) or_return
				push_splice_copy(splices, bufs, bom + rs.open_hi - 2, bom + rs.open_hi, group_xml[:], allocator) or_return
				if rs.has_spans {
					append(splices, edit.Splice{
						lo = u64(bom + rs.spans_lo),
						hi = u64(bom + rs.spans_hi),
					}) or_return
				}
			}
			return nil
		}

		// Non-self-closing row: update existing cells and batch missing-cell insertions by insertion offset.
		Pending_Ins :: struct {
			off:  int,
			edit: Cell_Patch,
		}
		ins_list := make([dynamic]Pending_Ins, allocator)
		defer delete(ins_list)
		inserted_any := false

		for ce in edits_for_row {
			if !cell_touches_ws(ce) {
				continue
			}
			above_s := -1
			if ce.val.kind == .Date && rnum > 1 {
				if as_v, ok_as := date_styles_at^[(u64(rnum - 1) << 16) | u64(ce.col)]; ok_as {
					above_s = as_v
				}
			}
			found_ci := -1
			for cs, ci in rs.cells {
				if cs.col == ce.col {
					found_ci = ci
					break
				}
			}
			if found_ci >= 0 {
				cs := &rs.cells[found_ci]
				if !ce.val_edited && ce.formula_kind == .Delete && !cs.has_formula {
					continue
				}
				// If clearing an unstyled cell and any subsequent `<c>` omits `r`, preserve a `<c r="..."/>`
				// placeholder so subsequent `r`-less cells do not shift left.
				preserve_slot := false
				if ce.formula_kind != .Set && ce.val.kind == .Clear && cs.style < 0 {
					for ci2 in found_ci + 1 ..< len(rs.cells) {
						if !rs.cells[ci2].has_r {
							preserve_slot = true
							break
						}
					}
				}
				used_s := format_patched_cell(cell_xml, ce.col, rnum, ce, cs.kept_no_t, cs.kept_no_t_no_s, cs.has_r, cs.style, above_s, preserve_slot, styles, ss_patcher, date_1904) or_return
				if used_s >= 0 {
					reserve(date_styles_at, len(date_styles_at^) + 1) or_return
					date_styles_at^[(u64(rnum) << 16) | u64(ce.col)] = used_s
				}
				push_splice_copy(splices, bufs, bom + cs.open_lo, bom + cs.close_hi, cell_xml[:], allocator) or_return
				if ce.formula_kind == .Set || ce.val.kind != .Clear {
					note_d(has_dim, dim_dirty, new_clo, new_chi, new_rlo, new_rhi, ce.col, rnum)
				}
			} else if cell_inserts_ws(ce) {
				ins_off := rs.end_tag_lo
				for cs in rs.cells {
					if cs.col > ce.col {
						ins_off = cs.open_lo
						break
					}
				}
				append(&ins_list, Pending_Ins{off = ins_off, edit = ce}) or_return
				note_d(has_dim, dim_dirty, new_clo, new_chi, new_rlo, new_rhi, ce.col, rnum)
				inserted_any = true
			}
		}

		if len(ins_list) > 0 {
			base_sort.by(ins_list[:], proc(a, b: Pending_Ins) -> bool {
				return a.off < b.off || (a.off == b.off && a.edit.col < b.edit.col)
			})
			k := 0
			for k < len(ins_list) {
				off := ins_list[k].off
				clear(group_xml)
				for k < len(ins_list) && ins_list[k].off == off {
					ce := ins_list[k].edit
					above_s := -1
					if ce.val.kind == .Date && rnum > 1 {
						if as_v, ok_as := date_styles_at^[(u64(rnum - 1) << 16) | u64(ce.col)]; ok_as {
							above_s = as_v
						}
					}
					used_s := format_patched_cell(cell_xml, ce.col, rnum, ce, nil, nil, false, -1, above_s, false, styles, ss_patcher, date_1904) or_return
					if used_s >= 0 {
						reserve(date_styles_at, len(date_styles_at^) + 1) or_return
						date_styles_at^[(u64(rnum) << 16) | u64(ce.col)] = used_s
					}
					append(group_xml, ..cell_xml[:]) or_return
					k += 1
				}
				push_splice_copy(splices, bufs, bom + off, bom + off, group_xml[:], allocator) or_return
			}
		}
		if inserted_any && rs.has_spans {
			append(splices, edit.Splice{
				lo = u64(bom + rs.spans_lo),
				hi = u64(bom + rs.spans_hi),
			}) or_return
		}
		return nil
	}

	// 2. Group cell edits by row_num.
	missing_rows := make([dynamic]u32, allocator)
	defer delete(missing_rows)
	ce_i := 0
	for ce_i < len(plan.cell_edits) {
		rnum := plan.cell_edits[ce_i].row_num
		ce_end := ce_i + 1
		for ce_end < len(plan.cell_edits) && plan.cell_edits[ce_end].row_num == rnum {
			ce_end += 1
		}
		edits_for_row := plan.cell_edits[ce_i:ce_end]
		ce_i = ce_end

		ri, row_exists := row_by_num[rnum]
		if !row_exists {
			// Check if any worksheet-inserting edit exists on this missing row.
			any_insert := false
			for ce in edits_for_row {
				if cell_inserts_ws(ce) {
					any_insert = true
					break
				}
			}
			if any_insert {
				append(&missing_rows, rnum) or_return
			}
			continue
		}

		patch_existing_row(
			&rows[ri], rnum, edits_for_row, bom, styles, ss_patcher, date_1904, &date_styles_at,
			has_dim, &dim_dirty, &new_clo, &new_chi, &new_rlo, &new_rhi,
			&splices, &bufs, &cell_xml, &group_xml, allocator,
		) or_return
	}

	// 3. Insert newly populated sparse rows + appended rows.
	// Build `(insert_off, row_xml)` grouped by insert offset so all insertions at `sd_close_lo` merge cleanly.
	Row_Ins :: struct {
		off:     int,
		row_num: u32,
		xml:     []u8,
	}
	row_ins := make([dynamic]Row_Ins, allocator)
	defer {
		for ri in row_ins { delete(ri.xml, allocator) }
		delete(row_ins)
	}

	find_row_insert_off :: proc(rows: []Ws_Row_Scan, sd_close_lo: int, rnum: u32) -> int {
		for rs in rows {
			if rs.row_num > rnum {
				return rs.open_lo
			}
		}
		return sd_close_lo
	}

	// Sparse gap rows edited by `cell_edits`.
	for mr in missing_rows {
		clear(&group_xml)
		rbuf: [24]u8
		rk := spell.put_i64(raw_data(rbuf[:]), i64(mr))
		append(&group_xml, ..transmute([]u8)string(`<row r="`)) or_return
		append(&group_xml, ..rbuf[:rk]) or_return
		append(&group_xml, ..transmute([]u8)string(`">`)) or_return
		for ce in plan.cell_edits {
			if ce.row_num != mr || !cell_inserts_ws(ce) { continue }
			above_s := -1
			if ce.val.kind == .Date && mr > 1 {
				if as_v, ok_as := date_styles_at[(u64(mr - 1) << 16) | u64(ce.col)]; ok_as {
					above_s = as_v
				}
			}
			used_s := format_patched_cell(&cell_xml, ce.col, mr, ce, nil, nil, false, -1, above_s, false, styles, ss_patcher, date_1904) or_return
			if used_s >= 0 {
				reserve(&date_styles_at, len(date_styles_at) + 1) or_return
				date_styles_at[(u64(mr) << 16) | u64(ce.col)] = used_s
			}
			append(&group_xml, ..cell_xml[:]) or_return
			note_dim(has_dim, &dim_dirty, &new_clo, &new_chi, &new_rlo, &new_rhi, ce.col, mr)
		}
		append(&group_xml, ..transmute([]u8)string(`</row>`)) or_return
		cp := slice.clone(group_xml[:], allocator) or_return
		off := find_row_insert_off(rows[:], sd_close_lo, mr)
		if _, aerr := append(&row_ins, Row_Ins{off = off, row_num = mr, xml = cp}); aerr != nil {
			delete(cp, allocator)
			return nil, aerr
		}
	}

	// Appended rows at end of sheet/table.
	for ar in plan.appended_rows {
		// Never emit a duplicate `<row r="N">` if row `N` already exists in `<sheetData>`!
		if ri, exists := row_by_num[ar.row_num]; exists {
			rs := &rows[ri]
			if ar.row_num in del_rows_set {
				// Trailing row deleted and immediately replaced by an appended row at the same `row_num`:
				// replace `[rs.open_lo, rs.close_hi)` with a single new `<row r="N">...</row>`.
				clear(&group_xml)
				rbuf: [24]u8
				rk := spell.put_i64(raw_data(rbuf[:]), i64(ar.row_num))
				append(&group_xml, ..transmute([]u8)string(`<row r="`)) or_return
				append(&group_xml, ..rbuf[:rk]) or_return
				append(&group_xml, ..transmute([]u8)string(`">`)) or_return
				for ac in ar.cells {
					if !cell_inserts_ws(ac) { continue }
					above_s := -1
					if ac.val.kind == .Date && ar.row_num > 1 {
						if as_v, ok_as := date_styles_at[(u64(ar.row_num - 1) << 16) | u64(ac.col)]; ok_as {
							above_s = as_v
						}
					}
					used_s := format_patched_cell(&cell_xml, ac.col, ar.row_num, ac, nil, nil, false, -1, above_s, false, styles, ss_patcher, date_1904) or_return
					if used_s >= 0 {
						reserve(&date_styles_at, len(date_styles_at) + 1) or_return
						date_styles_at[(u64(ar.row_num) << 16) | u64(ac.col)] = used_s
					}
					append(&group_xml, ..cell_xml[:]) or_return
					note_dim(has_dim, &dim_dirty, &new_clo, &new_chi, &new_rlo, &new_rhi, ac.col, ar.row_num)
				}
				append(&group_xml, ..transmute([]u8)string(`</row>`)) or_return
				push_splice_copy(&splices, &bufs, bom + rs.open_lo, bom + rs.close_hi, group_xml[:], allocator) or_return
				continue
			}

			// Existing surviving `<row r="N">`: refuse if hidden, merged, or colliding with existing data/formulas.
			if rs.hidden {
				return nil, edit.refuse(.Bad_Position, "cannot append row onto an existing hidden row")
			}
			if sheet_row_overlaps_merge(plan.merges, ar.row_num) {
				return nil, edit.refuse(.Bad_Position, "cannot append row overlapping a merged cell range")
			}
			for cs in rs.cells {
				if !cs.has_value && !cs.has_formula {
					continue
				}
				if !plan.is_table_slice {
					return nil, edit.refuse(.Bad_Position, "cannot append row: target physical row already contains data or formulas")
				}
				if cs.col >= plan.table_col_lo && cs.col <= plan.table_col_hi {
					return nil, edit.refuse(.Bad_Position, "cannot append row to Excel Table: cells below table already contain data or formulas")
				}
			}
			// Safe placeholder or sibling-column row: merge `ar.cells` into the existing `<row>`!
			patch_existing_row(
				rs, ar.row_num, ar.cells, bom, styles, ss_patcher, date_1904, &date_styles_at,
				has_dim, &dim_dirty, &new_clo, &new_chi, &new_rlo, &new_rhi,
				&splices, &bufs, &cell_xml, &group_xml, allocator,
			) or_return
			continue
		}

		clear(&group_xml)
		rbuf: [24]u8
		rk := spell.put_i64(raw_data(rbuf[:]), i64(ar.row_num))
		append(&group_xml, ..transmute([]u8)string(`<row r="`)) or_return
		append(&group_xml, ..rbuf[:rk]) or_return
		append(&group_xml, ..transmute([]u8)string(`">`)) or_return
		for ac in ar.cells {
			if !cell_inserts_ws(ac) { continue }
			above_s := -1
			if ac.val.kind == .Date && ar.row_num > 1 {
				if as_v, ok_as := date_styles_at[(u64(ar.row_num - 1) << 16) | u64(ac.col)]; ok_as {
					above_s = as_v
				}
			}
			used_s := format_patched_cell(&cell_xml, ac.col, ar.row_num, ac, nil, nil, false, -1, above_s, false, styles, ss_patcher, date_1904) or_return
			if used_s >= 0 {
				reserve(&date_styles_at, len(date_styles_at) + 1) or_return
				date_styles_at[(u64(ar.row_num) << 16) | u64(ac.col)] = used_s
			}
			append(&group_xml, ..cell_xml[:]) or_return
			note_dim(has_dim, &dim_dirty, &new_clo, &new_chi, &new_rlo, &new_rhi, ac.col, ar.row_num)
		}
		append(&group_xml, ..transmute([]u8)string(`</row>`)) or_return
		cp := slice.clone(group_xml[:], allocator) or_return
		off := find_row_insert_off(rows[:], sd_close_lo, ar.row_num)
		if _, aerr := append(&row_ins, Row_Ins{off = off, row_num = ar.row_num, xml = cp}); aerr != nil {
			delete(cp, allocator)
			return nil, aerr
		}
	}

	if len(row_ins) > 0 {
		if sd_self_closing {
			clear(&group_xml)
			append(&group_xml, '>') or_return
			base_sort.by(row_ins[:], proc(a, b: Row_Ins) -> bool { return a.row_num < b.row_num })
			for ri in row_ins {
				append(&group_xml, ..ri.xml) or_return
			}
			append(&group_xml, ..transmute([]u8)string(`</sheetData>`)) or_return
			push_splice_copy(&splices, &bufs, bom + sd_open_hi - 2, bom + sd_open_hi, group_xml[:], allocator) or_return
		} else {
			base_sort.by(row_ins[:], proc(a, b: Row_Ins) -> bool {
				return a.off < b.off || (a.off == b.off && a.row_num < b.row_num)
			})
			k := 0
			for k < len(row_ins) {
				off := row_ins[k].off
				clear(&group_xml)
				for k < len(row_ins) && row_ins[k].off == off {
					append(&group_xml, ..row_ins[k].xml) or_return
					k += 1
				}
				push_splice_copy(&splices, &bufs, bom + off, bom + off, group_xml[:], allocator) or_return
			}
		}
	}

	// 4. Update `<dimension ref="..."/>` if bounds expanded or trailing rows were deleted.
	if has_dim && len(plan.deleted_rows) > 0 && len(plan.appended_rows) == 0 {
		// Recompute max surviving row when trailing rows were deleted.
		max_surv := u32(0)
		for rs in rows {
			if !(rs.row_num in del_rows_set) && rs.row_num > max_surv {
				max_surv = rs.row_num
			}
		}
		for ri in row_ins {
			if ri.row_num > max_surv {
				max_surv = ri.row_num
			}
		}
		if max_surv > 0 && max_surv < new_rhi {
			new_rhi = max(max_surv, new_rlo)
			dim_dirty = true
		}
	}
	if has_dim && dim_dirty {
		b1, b2: [32]u8
		s1 := format_a1_ref(u32(new_clo), new_rlo, &b1)
		s2 := format_a1_ref(u32(new_chi), new_rhi, &b2)
		clear(&group_xml)
		append(&group_xml, ..transmute([]u8)s1) or_return
		if new_clo != new_chi || new_rlo != new_rhi {
			append(&group_xml, ':') or_return
			append(&group_xml, ..transmute([]u8)s2) or_return
		}
		push_splice_copy(&splices, &bufs, bom + dim_val_lo, bom + dim_val_hi, group_xml[:], allocator) or_return
	}

	if len(splices) == 0 {
		cp := slice.clone(ws_bytes, allocator) or_return
		return cp, nil
	}
	patched, recs, rew := edit.apply_splices(ws_bytes, splices[:], allocator) or_return
	delete(recs, allocator)
	delete(rew, allocator)
	return patched, nil
}

// Splices `fullCalcOnLoad="1"` onto `<calcPr>` in `xl/workbook.xml`, or inserts `<calcPr fullCalcOnLoad="1"/>`
// before `<extLst>` / `</workbook>` when absent and `insert_if_missing` is true.
@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_workbook_xml :: proc(
	wb_bytes: []u8,
	insert_if_missing: bool,
	allocator: runtime.Allocator,
) -> (out: []u8, changed: bool, err: edit.Error) {
	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, wb_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, false, edit.refuse(.Invalid_Result, "malformed workbook.xml")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)

	has_calc_pr := false
	calc_pr_self := false
	calc_pr_open_hi := 0
	has_full_calc := false
	full_calc_val_lo, full_calc_val_hi := 0, 0
	full_calc_already_one := false
	insert_before_lo := -1
	wb_close_lo := -1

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
			if cur_d == 2 {
				if loc == "calcPr" {
					has_calc_pr = true
					calc_pr_self = tok.self_closing
					calc_pr_open_hi = tok.hi
					if fc_a, has_fc := xml_find_attr(xml_attrs(&xr), "fullCalcOnLoad"); has_fc {
						has_full_calc = true
						full_calc_val_lo = fc_a.val_lo
						full_calc_val_hi = fc_a.val_hi
						if fv, verr := xml_attr_value(fc_a, &scratch); verr == nil && fv == "1" {
							full_calc_already_one = true
						}
					}
				} else if insert_before_lo < 0 {
					// ECMA-376 CT_Workbook element order: `<calcPr>` precedes these children.
					switch loc {
					case "oleSize", "customWorkbookViews", "pivotCaches", "smartTagPr", "smartTagTypes",
					     "webPublishing", "fileRecoveryPr", "webPublishObjects", "extLst":
						insert_before_lo = tok.lo
					}
				}
			}
		case .End_Elem:
			if xr.depth == 0 && xml_tok_local(tok) == "workbook" {
				wb_close_lo = tok.lo
			}
		}
	}

	splices: [1]edit.Splice
	if has_calc_pr {
		if full_calc_already_one {
			return nil, false, nil
		}
		if has_full_calc {
			splices[0] = {
				lo   = u64(bom + full_calc_val_lo),
				hi   = u64(bom + full_calc_val_hi),
				text = transmute([]u8)string("1"),
			}
		} else {
			ins_at := calc_pr_open_hi - (2 if calc_pr_self else 1)
			splices[0] = {
				lo   = u64(bom + ins_at),
				hi   = u64(bom + ins_at),
				text = transmute([]u8)string(` fullCalcOnLoad="1"`),
			}
		}
	} else if insert_if_missing && wb_close_lo >= 0 {
		ins_at := insert_before_lo if insert_before_lo >= 0 else wb_close_lo
		splices[0] = {
			lo   = u64(bom + ins_at),
			hi   = u64(bom + ins_at),
			text = transmute([]u8)string(`<calcPr fullCalcOnLoad="1"/>`),
		}
	} else {
		return nil, false, nil
	}

	patched, recs, rew := edit.apply_splices(wb_bytes, splices[:], allocator) or_return
	delete(recs, allocator)
	delete(rew, allocator)
	return patched, true, nil
}

// Splices `refreshOnLoad="1"` onto root `<pivotCacheDefinition>`.
@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_pivot_cache_xml :: proc(
	pc_bytes: []u8,
	allocator: runtime.Allocator,
) -> (out: []u8, changed: bool, err: edit.Error) {
	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, pc_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, false, edit.refuse(.Invalid_Result, "malformed pivotCacheDefinition XML")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, false, edit.refuse(.Invalid_Result, "malformed pivotCacheDefinition XML")
		}
		if tok.kind == .Eof {
			return nil, false, nil
		}
		if tok.kind == .Start_Elem && xml_tok_local(tok) == "pivotCacheDefinition" {
			splices: [1]edit.Splice
			if ra, has_r := xml_find_attr(xml_attrs(&xr), "refreshOnLoad"); has_r {
				if rv, verr := xml_attr_value(ra, &scratch); verr == nil && rv == "1" {
					return nil, false, nil
				}
				splices[0] = {
					lo   = u64(bom + ra.val_lo),
					hi   = u64(bom + ra.val_hi),
					text = transmute([]u8)string("1"),
				}
			} else {
				ins_at := tok.hi - (2 if tok.self_closing else 1)
				splices[0] = {
					lo   = u64(bom + ins_at),
					hi   = u64(bom + ins_at),
					text = transmute([]u8)string(` refreshOnLoad="1"`),
				}
			}
			patched, recs, rew := edit.apply_splices(pc_bytes, splices[:], allocator) or_return
			delete(recs, allocator)
			delete(rew, allocator)
			return patched, true, nil
		}
	}
}

// Expands `ref` attribute on `<table>` and `<autoFilter>` in `xl/tables/table*.xml` to `new_rhi`.
@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_table_xml :: proc(
	tbl_bytes: []u8,
	new_rhi: u32,
	allocator: runtime.Allocator,
) -> (out: []u8, changed: bool, err: edit.Error) {
	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, tbl_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, false, edit.refuse(.Invalid_Result, "malformed table XML")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	splices := make([dynamic]edit.Splice, allocator)
	defer delete(splices)
	bufs := make([dynamic][]u8, allocator)
	defer {
		for b in bufs { delete(b, allocator) }
		delete(bufs)
	}
	rbuf := make([dynamic]u8, allocator)
	defer delete(rbuf)

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, false, edit.refuse(.Invalid_Result, "malformed table XML")
		}
		if tok.kind == .Eof {
			break
		}
		if tok.kind == .Start_Elem {
			loc := xml_tok_local(tok)
			cur_d := xr.depth + (1 if tok.self_closing else 0)
			if (loc == "table" && cur_d == 1) || (loc == "autoFilter" && cur_d == 2) {
				if ra, has_r := xml_find_attr(xml_attrs(&xr), "ref"); has_r {
					if rv, verr := xml_attr_value(ra, &scratch); verr == nil {
						_, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(rv)
						if rok && !has_sh && new_rhi > rhi {
							b1, b2: [32]u8
							s1 := format_a1_ref(u32(clo), rlo, &b1)
							s2 := format_a1_ref(u32(chi), new_rhi, &b2)
							clear(&rbuf)
							append(&rbuf, ..transmute([]u8)s1) or_return
							append(&rbuf, ':') or_return
							append(&rbuf, ..transmute([]u8)s2) or_return
							push_splice_copy(&splices, &bufs, bom + ra.val_lo, bom + ra.val_hi, rbuf[:], allocator) or_return
						}
					}
				}
			}
		}
	}

	if len(splices) == 0 {
		return nil, false, nil
	}
	patched, recs, rew := edit.apply_splices(tbl_bytes, splices[:], allocator) or_return
	delete(recs, allocator)
	delete(rew, allocator)
	return patched, true, nil
}

@(private)
Comment_Coord :: struct {
	row_num: u32,
	col:     u32,
}

// Surgically updates, inserts, or deletes legacy cell notes in `xl/commentsN.xml`.
// Updating splices only `<text>` (touching zero VML); inserting appends `<comment>` into `<commentList>`;
// deleting splices out `<comment>` and appends its `(row_num, col)` to `deleted_out` so the caller can
// splice out the matching VML `<v:shape>`.
@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_comments_xml :: proc(
	xml_bytes: []u8,
	edits: []Cell_Patch,
	deleted_out: ^[dynamic]Comment_Coord,
	inserted_out: ^[dynamic]Comment_Coord,
	allocator: runtime.Allocator,
) -> (out: []u8, changed: bool, err: edit.Error) {
	if len(edits) == 0 {
		return nil, false, nil
	}

	edit_by_coord := make(map[u64]int, len(edits), allocator)
	defer delete(edit_by_coord)
	for ce, idx in edits {
		key := (u64(ce.row_num) << 16) | u64(ce.col)
		reserve(&edit_by_coord, len(edit_by_coord) + 1) or_return
		edit_by_coord[key] = idx
	}
	matched := make([]bool, len(edits), allocator) or_return
	defer delete(matched, allocator)

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, xml_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, false, edit.refuse(.Invalid_Result, "malformed comments XML")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	splices := make([dynamic]edit.Splice, allocator)
	defer delete(splices)
	bufs := make([dynamic][]u8, allocator)
	defer {
		for b in bufs { delete(b, allocator) }
		delete(bufs)
	}
	repl := make([dynamic]u8, allocator)
	defer delete(repl)

	has_authors := false
	authors_self := false
	authors_open_hi := 0
	authors_close_lo := -1
	in_authors := false
	authors_depth := 0
	author_count := 0

	has_clist := false
	clist_self := false
	clist_open_hi := 0
	clist_close_lo := -1

	in_comment := false
	comment_depth := 0
	comment_lo := 0
	comment_open_hi := 0
	cur_row := u32(0)
	cur_col := u32(0)
	cur_valid := false

	in_text := false
	text_depth := 0
	has_text := false
	text_lo := 0
	text_hi := 0

	emit_comment_text :: proc(dst: ^[dynamic]u8, text: string) -> runtime.Allocator_Error {
		if needs_xml_space_preserve(text) {
			append(dst, ..transmute([]u8)string(`<text><t xml:space="preserve">`)) or_return
		} else {
			append(dst, ..transmute([]u8)string(`<text><t>`)) or_return
		}
		xml_append_escaped(dst, text) or_return
		append(dst, ..transmute([]u8)string(`</t></text>`)) or_return
		return nil
	}

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, false, edit.refuse(.Invalid_Result, "malformed comments XML")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			cur_d := xr.depth + (1 if tok.self_closing else 0)
			if !in_comment {
				if loc == "authors" && cur_d == 2 {
					has_authors = true
					authors_self = tok.self_closing
					authors_open_hi = tok.hi
					if !tok.self_closing {
						in_authors = true
						authors_depth = xr.depth
					}
				} else if in_authors && loc == "author" && cur_d == authors_depth + 1 {
					author_count += 1
				} else if loc == "commentList" && cur_d == 2 {
					has_clist = true
					clist_self = tok.self_closing
					clist_open_hi = tok.hi
				} else if loc == "comment" {
					c_row := u32(0)
					c_col := u32(0)
					c_valid := false
					if ref_a, has_ref := xml_find_attr(xml_attrs(&xr), "ref"); has_ref {
						if rv, verr := xml_attr_value(ref_a, &scratch); verr == nil {
							if c, r, rok := parse_cell_ref(rv); rok && r <= u64(MAX_SHEET_ROWS) {
								c_col = u32(c)
								c_row = u32(r)
								c_valid = true
							}
						}
					}
					if tok.self_closing {
						if c_valid {
							if ei, ok := edit_by_coord[(u64(c_row) << 16) | u64(c_col)]; ok {
								matched[ei] = true
								ce := edits[ei]
								if ce.comment_kind == .Delete {
									append(&splices, edit.Splice{lo = u64(bom + tok.lo), hi = u64(bom + tok.hi)}) or_return
									append(deleted_out, Comment_Coord{row_num = ce.row_num, col = ce.col}) or_return
								} else if ce.comment_kind == .Set {
									clear(&repl)
									append(&repl, '>') or_return
									emit_comment_text(&repl, ce.comment_text) or_return
									append(&repl, ..transmute([]u8)string(`</comment>`)) or_return
									push_splice_copy(&splices, &bufs, bom + tok.hi - 2, bom + tok.hi, repl[:], allocator) or_return
								}
							}
						}
					} else {
						in_comment = true
						comment_depth = xr.depth
						comment_lo = tok.lo
						comment_open_hi = tok.hi
						cur_row = c_row
						cur_col = c_col
						cur_valid = c_valid
						in_text = false
						has_text = false
						text_lo = 0
						text_hi = 0
					}
				}
			} else if !in_text && !has_text {
				if loc == "text" && cur_d == comment_depth + 1 {
					has_text = true
					text_lo = tok.lo
					text_hi = tok.hi
					if !tok.self_closing {
						in_text = true
						text_depth = xr.depth
					}
				}
			}
		case .End_Elem:
			if in_comment {
				if in_text && xr.depth < text_depth {
					text_hi = tok.hi
					in_text = false
				}
				if xr.depth < comment_depth {
					in_comment = false
					if cur_valid {
						if ei, ok := edit_by_coord[(u64(cur_row) << 16) | u64(cur_col)]; ok {
							matched[ei] = true
							ce := edits[ei]
							if ce.comment_kind == .Delete {
								append(&splices, edit.Splice{lo = u64(bom + comment_lo), hi = u64(bom + tok.hi)}) or_return
								append(deleted_out, Comment_Coord{row_num = ce.row_num, col = ce.col}) or_return
							} else if ce.comment_kind == .Set {
								clear(&repl)
								emit_comment_text(&repl, ce.comment_text) or_return
								if has_text {
									push_splice_copy(&splices, &bufs, bom + text_lo, bom + text_hi, repl[:], allocator) or_return
								} else {
									push_splice_copy(&splices, &bufs, bom + tok.lo, bom + tok.lo, repl[:], allocator) or_return
								}
							}
						}
					}
					_ = comment_open_hi
				}
			} else if in_authors && xr.depth < authors_depth {
				in_authors = false
				authors_close_lo = tok.lo
			} else if has_clist && !clist_self && xr.depth == 1 && xml_tok_local(tok) == "commentList" {
				clist_close_lo = tok.lo
			}
		}
	}

	// Insert brand-new legacy comments (`comment_kind == .Set` with no existing `<comment>`).
	has_new_comments := false
	for ce, ei in edits {
		if !matched[ei] && ce.comment_kind == .Set {
			has_new_comments = true
			break
		}
	}
	if has_new_comments {
		if !has_clist || (!clist_self && clist_close_lo < 0) {
			return nil, false, edit.refuse(.Invalid_Result, "malformed comments XML: missing commentList")
		}
		if has_authors && author_count == 0 {
			if authors_self {
				push_splice_copy(&splices, &bufs, bom + authors_open_hi - 2, bom + authors_open_hi, transmute([]u8)string(`><author/></authors>`), allocator) or_return
			} else if authors_close_lo >= 0 {
				push_splice_copy(&splices, &bufs, bom + authors_close_lo, bom + authors_close_lo, transmute([]u8)string(`<author/>`), allocator) or_return
			}
		}
		clear(&repl)
		if clist_self {
			append(&repl, '>') or_return
		}
		for ce, ei in edits {
			if matched[ei] || ce.comment_kind != .Set {
				continue
			}
			rbuf: [32]u8
			ref := format_a1_ref(ce.col, ce.row_num, &rbuf)
			append(&repl, ..transmute([]u8)string(`<comment ref="`)) or_return
			append(&repl, ..transmute([]u8)ref) or_return
			append(&repl, ..transmute([]u8)string(`" authorId="0">`)) or_return
			emit_comment_text(&repl, ce.comment_text) or_return
			append(&repl, ..transmute([]u8)string(`</comment>`)) or_return
			append(inserted_out, Comment_Coord{row_num = ce.row_num, col = ce.col}) or_return
		}
		if clist_self {
			append(&repl, ..transmute([]u8)string(`</commentList>`)) or_return
			push_splice_copy(&splices, &bufs, bom + clist_open_hi - 2, bom + clist_open_hi, repl[:], allocator) or_return
		} else {
			push_splice_copy(&splices, &bufs, bom + clist_close_lo, bom + clist_close_lo, repl[:], allocator) or_return
		}
	}

	if len(splices) == 0 {
		return nil, false, nil
	}
	patched, recs, rew := edit.apply_splices(xml_bytes, splices[:], allocator) or_return
	delete(recs, allocator)
	delete(rew, allocator)
	return patched, true, nil
}

// Splices out `<v:shape>` elements in `xl/drawings/vmlDrawingN.vml` whose `<x:ClientData>` carries
// `<x:Row>` == `row_num - 1` and `<x:Column>` == `col` for any deleted legacy comment, and appends
// minimal note `<v:shape>` elements before `</xml>` for any newly inserted legacy comments.
// Refuses cleanly if the VML drawing XML is malformed.
@(private, require_results, optimization_mode = "favor_size")
xlsx_patch_vml_drawing_xml :: proc(
	vml_bytes: []u8,
	deleted: []Comment_Coord,
	inserted: []Comment_Coord,
	allocator: runtime.Allocator,
) -> (out: []u8, changed: bool, err: edit.Error) {
	if len(deleted) == 0 && len(inserted) == 0 {
		return nil, false, nil
	}

	del_set := make(map[u64]struct{}, len(deleted), allocator)
	defer delete(del_set)
	for d in deleted {
		if d.row_num == 0 {
			continue
		}
		key := (u64(d.row_num - 1) << 16) | u64(d.col)
		reserve(&del_set, len(del_set) + 1) or_return
		del_set[key] = {}
	}

	xr: Xml_Reader
	if rerr := xml_reader_init(&xr, vml_bytes, 64, true, nil, 0, allocator); rerr != nil {
		return nil, false, edit.refuse(.Invalid_Result, "malformed VML drawing XML")
	}
	defer xml_reader_destroy(&xr)
	bom := xr.bom

	splices := make([dynamic]edit.Splice, allocator)
	defer delete(splices)
	bufs := make([dynamic][]u8, allocator)
	defer {
		for b in bufs { delete(b, allocator) }
		delete(bufs)
	}
	row_buf := make([dynamic]u8, allocator)
	defer delete(row_buf)
	col_buf := make([dynamic]u8, allocator)
	defer delete(col_buf)
	attr_scratch := make([dynamic]u8, allocator)
	defer delete(attr_scratch)

	in_shape := false
	shape_depth := 0
	shape_lo := 0
	in_cd := false
	cd_depth := 0
	in_row := false
	row_depth := 0
	in_col := false
	col_depth := 0
	has_row := false
	has_col := false
	vml_row := u64(0)
	vml_col := u64(0)
	xml_close_lo := -1
	has_note_type := false
	max_shape_id := u64(1024)

	for {
		tok, terr := xml_next(&xr)
		if terr != nil {
			return nil, false, edit.refuse(.Invalid_Result, "malformed VML drawing XML")
		}
		if tok.kind == .Eof {
			break
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if loc == "shapetype" {
				if id_a, has_id := xml_find_attr(xml_attrs(&xr), "id"); has_id {
					if idv, iderr := xml_attr_value(id_a, &attr_scratch); iderr == nil && idv == "_x0000_t202" {
						has_note_type = true
					}
				}
			}
			if !in_shape {
				if loc == "shape" {
					if id_a, has_id := xml_find_attr(xml_attrs(&xr), "id"); has_id {
						if idv, iderr := xml_attr_value(id_a, &attr_scratch); iderr == nil && strings.has_prefix(idv, "_x0000_s") {
							if sid, ok := parse_uint_range(idv[8:], 1, max(u64)); ok && sid > max_shape_id {
								max_shape_id = sid
							}
						}
					}
				}
				if loc == "shape" && !tok.self_closing {
					in_shape = true
					shape_depth = xr.depth
					shape_lo = tok.lo
					in_cd = false
					in_row = false
					in_col = false
					has_row = false
					has_col = false
					vml_row = 0
					vml_col = 0
				}
			} else if !in_cd {
				if loc == "ClientData" && !tok.self_closing {
					is_note := false
					if ot_a, has_ot := xml_find_attr(xml_attrs(&xr), "ObjectType"); has_ot {
						if otv, oterr := xml_attr_value(ot_a, &row_buf); oterr == nil && otv == "Note" {
							is_note = true
						}
					}
					if is_note {
						in_cd = true
						cd_depth = xr.depth
						in_row = false
						in_col = false
					}
				}
			} else if !in_row && !in_col {
				if loc == "Row" && !tok.self_closing {
					in_row = true
					row_depth = xr.depth
					clear(&row_buf)
				} else if loc == "Column" && !tok.self_closing {
					in_col = true
					col_depth = xr.depth
					clear(&col_buf)
				}
			}
		case .Text:
			if in_row {
				if uerr := xml_unescape_append(&row_buf, tok.text, tok.is_cdata, tok.has_amp); uerr != nil {
					if ae, is_ae := uerr.(runtime.Allocator_Error); is_ae { return nil, false, ae }
					return nil, false, edit.refuse(.Invalid_Result, "malformed VML drawing XML")
				}
			} else if in_col {
				if uerr := xml_unescape_append(&col_buf, tok.text, tok.is_cdata, tok.has_amp); uerr != nil {
					if ae, is_ae := uerr.(runtime.Allocator_Error); is_ae { return nil, false, ae }
					return nil, false, edit.refuse(.Invalid_Result, "malformed VML drawing XML")
				}
			}
		case .End_Elem:
			if xr.depth == 0 && xml_tok_local(tok) == "xml" {
				xml_close_lo = tok.lo
			}
			if in_shape {
				if in_row && xr.depth < row_depth {
					in_row = false
					s := strings.trim_space(string(row_buf[:]))
					if rv, rok := parse_uint_range(s, 0, u64(MAX_SHEET_ROWS)); rok {
						vml_row = rv
						has_row = true
					}
				}
				if in_col && xr.depth < col_depth {
					in_col = false
					s := strings.trim_space(string(col_buf[:]))
					if cv, cok := parse_uint_range(s, 0, u64(MAX_SHEET_COLS)); cok {
						vml_col = cv
						has_col = true
					}
				}
				if in_cd && xr.depth < cd_depth {
					in_cd = false
				}
				if xr.depth < shape_depth {
					in_shape = false
					if has_row && has_col {
						if ((vml_row << 16) | vml_col) in del_set {
							append(&splices, edit.Splice{lo = u64(bom + shape_lo), hi = u64(bom + tok.hi)}) or_return
						}
					}
				}
			}
		}
	}

	if len(inserted) > 0 && xml_close_lo >= 0 {
		ins_xml := make([dynamic]u8, 0, 512, allocator)
		defer delete(ins_xml)
		if !has_note_type {
			append(&ins_xml, ..transmute([]u8)string(
				`<v:shapetype id="_x0000_t202" coordsize="21600,21600" o:spt="202" path="m,l,21600r21600,l21600,xe">` +
				`<v:stroke joinstyle="miter"/><v:path gradientshapeok="t" o:connecttype="rect"/></v:shapetype>`,
			)) or_return
		}
		for ic in inserted {
			if ic.row_num == 0 {
				continue
			}
			max_shape_id += 1
			nbuf: [24]u8
			append(&ins_xml, ..transmute([]u8)string(`<v:shape id="_x0000_s`)) or_return
			sk := spell.put_u64(raw_data(nbuf[:]), max_shape_id)
			append(&ins_xml, ..nbuf[:sk]) or_return
			append(&ins_xml, ..transmute([]u8)string(
				`" type="#_x0000_t202" style="position:absolute;visibility:hidden" fillcolor="#ffffe1" o:insetmode="auto">` +
				`<v:fill color2="#ffffe1"/><v:shadow color="black" obscured="t"/><v:path o:connecttype="none"/>` +
				`<v:textbox style="mso-direction-alt:auto"><div style="text-align:left"/></v:textbox>` +
				`<x:ClientData ObjectType="Note"><x:MoveWithCells/><x:SizeWithCells/><x:AutoFill>False</x:AutoFill><x:Row>`,
			)) or_return
			rk := spell.put_u64(raw_data(nbuf[:]), u64(ic.row_num - 1))
			append(&ins_xml, ..nbuf[:rk]) or_return
			append(&ins_xml, ..transmute([]u8)string(`</x:Row><x:Column>`)) or_return
			ck := spell.put_u64(raw_data(nbuf[:]), u64(ic.col))
			append(&ins_xml, ..nbuf[:ck]) or_return
			append(&ins_xml, ..transmute([]u8)string(`</x:Column></x:ClientData></v:shape>`)) or_return
		}
		if len(ins_xml) > 0 {
			push_splice_copy(&splices, &bufs, bom + xml_close_lo, bom + xml_close_lo, ins_xml[:], allocator) or_return
		}
	}

	if len(splices) == 0 {
		return nil, false, nil
	}
	patched, recs, rew := edit.apply_splices(vml_bytes, splices[:], allocator) or_return
	delete(recs, allocator)
	delete(rew, allocator)
	return patched, true, nil
}
