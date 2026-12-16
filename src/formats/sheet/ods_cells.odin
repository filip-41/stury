package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// OpenDocument Spreadsheet (`.ods`) style tracking, attribute decoding, cell text/value
// parsing, space-repeat expansion, and bounded row/column repeat flushing.

@(private)
Ods_Cell_Style :: struct {
	data_name: string,
	has_props: bool,
}

@(private)
Ods_Style_Family :: enum u8 {
	None,
	Table,
	Row,
	Col,
	Cell,
}

// Shared `<office:automatic-styles>`/`<office:styles>` state used by `ods_collect_table_names`,
// `ods_parse_content_xml`, and `ods_inspect_content_xml`, pre-populated from `styles.xml` when present.
@(private)
Ods_Style_State :: struct {
	hidden_sheets:     map[string]struct{},
	hidden_rows:       map[string]struct{},
	hidden_cols:       map[string]struct{},
	date_data:         map[string]struct{},
	cell_styles:       map[string]Ods_Cell_Style,
	track_row_col:     bool,
	track_cell_styles: bool,
	cur_family:        Ods_Style_Family,
	depth:             int,
	cur_name:          string,
	cur_data:          string,
	cur_props:         bool,
	meta_mem:          ^u64,
	mem_limit:         u64,
	allocator:         runtime.Allocator,
}

@(private)
ods_style_init :: proc(
	st: ^Ods_Style_State,
	track_row_col: bool,
	track_cell_styles: bool,
	allocator: runtime.Allocator,
	meta_mem: ^u64 = nil,
	mem_limit: u64 = 0,
) {
	st^ = {
		hidden_sheets     = make(map[string]struct{}, 8, allocator),
		track_row_col     = track_row_col,
		track_cell_styles = track_cell_styles,
		meta_mem          = meta_mem,
		mem_limit         = mem_limit,
		allocator         = allocator,
	}
	if track_row_col {
		st.hidden_rows = make(map[string]struct{}, 8, allocator)
		st.hidden_cols = make(map[string]struct{}, 8, allocator)
	}
	if track_cell_styles {
		st.date_data = make(map[string]struct{}, 8, allocator)
		st.cell_styles = make(map[string]Ods_Cell_Style, 8, allocator)
	}
}

@(private)
ods_style_destroy :: proc(st: ^Ods_Style_State) {
	a := st.allocator
	for k in st.hidden_sheets { delete(k, a) }
	for k in st.hidden_rows { delete(k, a) }
	for k in st.hidden_cols { delete(k, a) }
	for k in st.date_data { delete(k, a) }
	for k, v in st.cell_styles {
		delete(k, a)
		delete(v.data_name, a)
	}
	delete(st.hidden_sheets)
	delete(st.hidden_rows)
	delete(st.hidden_cols)
	delete(st.date_data)
	delete(st.cell_styles)
	delete(st.cur_name, a)
	delete(st.cur_data, a)
	st^ = {}
}

@(private = "file", require_results)
ods_add_style_name :: proc(
	m: ^map[string]struct{},
	name: string,
	meta_mem: ^u64,
	mem_limit: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	if len(name) == 0 || name in m^ {
		return nil
	}
	if meta_mem != nil {
		add := u64(len(name)) + size_of(string)
		if add > max(u64) - meta_mem^ || meta_mem^ + add > mem_limit {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		meta_mem^ += add
	}
	reserve(m, len(m^) + 1) or_return
	m^[strings.clone(name, allocator) or_return] = {}
	return nil
}

@(private = "file", require_results)
ods_record_cell_style :: proc(st: ^Ods_Style_State, name, data_name: string, has_props: bool) -> runtime.Allocator_Error {
	if len(name) == 0 || name in st.cell_styles {
		return nil
	}
	reserve(&st.cell_styles, len(st.cell_styles) + 1) or_return
	k := strings.clone(name, st.allocator) or_return
	v, verr := strings.clone(data_name, st.allocator)
	if verr != nil {
		delete(k, st.allocator)
		return verr
	}
	st.cell_styles[k] = {data_name = v, has_props = has_props}
	return nil
}

@(private, require_results)
ods_style_start :: proc(
	st: ^Ods_Style_State,
	xr: ^Xml_Reader,
	tok: Xml_Token,
	loc: string,
	scratch: ^[dynamic]u8,
) -> tape.Error {
	if st.track_cell_styles && (loc == "date-style" || loc == "time-style" || loc == "duration-style") {
		if na, ok := ods_find_attr(xml_attrs(xr), "style:name", "name"); ok {
			nm := xml_attr_value(na, scratch) or_return
			ods_add_style_name(&st.date_data, nm, nil, 0, st.allocator) or_return
		}
		return nil
	}
	if st.cur_family == .None {
		if loc != "style" {
			return nil
		}
		attrs := xml_attrs(xr)
		fam := ""
		if fa, ok := ods_find_attr(attrs, "style:family", "family"); ok {
			fam = xml_attr_value(fa, scratch) or_return
		}
		if fam == "table-cell" {
			if !st.track_cell_styles {
				return nil
			}
			na, has_name := ods_find_attr(attrs, "style:name", "name")
			if !has_name {
				return nil
			}
			nm := xml_attr_value(na, scratch) or_return
			delete(st.cur_name, st.allocator)
			st.cur_name = ""
			delete(st.cur_data, st.allocator)
			st.cur_data = ""
			st.cur_name = strings.clone(nm, st.allocator) or_return
			dv := ""
			if da, ok2 := ods_find_attr(attrs, "style:data-style-name", "data-style-name"); ok2 {
				dv = xml_attr_value(da, scratch) or_return
			}
			if tok.self_closing {
				ods_record_cell_style(st, st.cur_name, dv, false) or_return
			} else {
				st.cur_data = strings.clone(dv, st.allocator) or_return
				st.cur_props = false
				st.cur_family = .Cell
				st.depth = xr.depth
			}
			return nil
		}
		if tok.self_closing {
			return nil
		}
		new_fam := Ods_Style_Family.None
		if fam == "table" {
			new_fam = .Table
		} else if st.track_row_col && fam == "table-row" {
			new_fam = .Row
		} else if st.track_row_col && fam == "table-column" {
			new_fam = .Col
		}
		if new_fam != .None {
			if na, ok := ods_find_attr(attrs, "style:name", "name"); ok {
				nm := xml_attr_value(na, scratch) or_return
				delete(st.cur_name, st.allocator)
				st.cur_name = ""
				st.cur_name = strings.clone(nm, st.allocator) or_return
				st.cur_family = new_fam
				st.depth = xr.depth
			}
		}
		return nil
	}
	if st.cur_family == .Cell {
		if strings.has_suffix(loc, "-properties") {
			st.cur_props = true
		}
		return nil
	}
	if loc == "table-properties" && st.cur_family == .Table {
		if da, ok := ods_find_attr(xml_attrs(xr), "table:display", "display"); ok {
			dv := xml_attr_value(da, scratch) or_return
			if dv == "false" || dv == "0" {
				ods_add_style_name(&st.hidden_sheets, st.cur_name, st.meta_mem, st.mem_limit, st.allocator) or_return
			}
		}
	} else if st.track_row_col && ((loc == "table-row-properties" && st.cur_family == .Row) || (loc == "table-column-properties" && st.cur_family == .Col)) {
		if va, ok := ods_find_attr(xml_attrs(xr), "table:visibility", "visibility"); ok {
			vv := xml_attr_value(va, scratch) or_return
			if ods_visibility_is_hidden(vv) {
				target := &st.hidden_rows if st.cur_family == .Row else &st.hidden_cols
				ods_add_style_name(target, st.cur_name, st.meta_mem, st.mem_limit, st.allocator) or_return
			}
		}
	}
	return nil
}

@(private, require_results)
ods_style_end :: proc(st: ^Ods_Style_State, depth: int) -> tape.Error {
	if st.cur_family != .None && depth < st.depth {
		was_cell := st.cur_family == .Cell
		st.cur_family = .None
		if was_cell {
			ods_record_cell_style(st, st.cur_name, st.cur_data, st.cur_props) or_return
		}
	}
	return nil
}

// Scans an optional `styles.xml` archive entry into `st` so named/hidden styles defined
// outside `content.xml` are honored during read and inspect.
@(private, require_results)
ods_style_parse_xml :: #force_no_inline proc(
	st: ^Ods_Style_State,
	xml_bytes: []u8,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (tolerated: bool, err: tape.Error) {
	if len(xml_bytes) == 0 {
		return false, nil
	}
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			ods_style_start(st, &xr, tok, xml_tok_local(tok), &scratch) or_return
		case .End_Elem:
			ods_style_end(st, xr.depth) or_return
		}
	}
}

@(private = "file", require_results)
ods_parse_repeat_hidden_attrs :: proc(
	attrs: []Xml_Attr,
	rep_exact, rep_local: string,
	hidden_styles: ^map[string]struct{},
	scratch: ^[dynamic]u8,
) -> (rep: u64, hidden: bool, err: tape.Error) {
	rep = 1
	if a, ok := ods_find_attr(attrs, rep_exact, rep_local); ok {
		rs := xml_attr_value(a, scratch) or_return
		r_u64, rok := parse_uint_range(rs, 1, max(u64))
		if !rok {
			return 0, false, fault_at(0, .Bad_Attribute)
		}
		rep = r_u64
	}
	if va, vok := ods_find_attr(attrs, "table:visibility", "visibility"); vok {
		vv := xml_attr_value(va, scratch) or_return
		hidden = ods_visibility_is_hidden(vv)
	} else if sa, sok := ods_find_attr(attrs, "table:style-name", "style-name"); sok {
		sn := xml_attr_value(sa, scratch) or_return
		hidden = sn in hidden_styles^
	}
	return rep, hidden, nil
}

@(private, require_results)
ods_parse_table_attrs :: proc(
	attrs: []Xml_Attr,
	hidden_sheets: ^map[string]struct{},
	scratch: ^[dynamic]u8,
) -> (name: string, hidden: bool, err: tape.Error) {
	if sa, ok := ods_find_attr(attrs, "table:style-name", "style-name"); ok {
		sn := xml_attr_value(sa, scratch) or_return
		if sn in hidden_sheets^ {
			hidden = true
		}
	}
	if na, ok := ods_find_attr(attrs, "table:name", "name"); ok {
		name = xml_attr_value(na, scratch) or_return
	}
	return name, hidden, nil
}

@(private, require_results)
ods_parse_col_attrs :: proc(attrs: []Xml_Attr, hidden_styles: ^map[string]struct{}, scratch: ^[dynamic]u8) -> (rep: u64, hidden: bool, err: tape.Error) {
	return ods_parse_repeat_hidden_attrs(attrs, "table:number-columns-repeated", "number-columns-repeated", hidden_styles, scratch)
}

@(private, require_results)
ods_parse_row_attrs :: #force_inline proc(attrs: []Xml_Attr, hidden_styles: ^map[string]struct{}, scratch: ^[dynamic]u8) -> (rep: u64, hidden: bool, err: tape.Error) {
	return ods_parse_repeat_hidden_attrs(attrs, "table:number-rows-repeated", "number-rows-repeated", hidden_styles, scratch)
}

// Strips an optional OpenFormula (`of:`) or legacy OpenOffice (`oooc:`) namespace prefix.
@(private)
strip_ods_formula_ns :: proc "contextless" (raw: string) -> string {
	if len(raw) >= 3 && raw[0] == 'o' && raw[1] == 'f' && raw[2] == ':' {
		return raw[3:]
	}
	if len(raw) >= 5 && raw[0] == 'o' && raw[1] == 'o' && raw[2] == 'o' && raw[3] == 'c' && raw[4] == ':' {
		return raw[5:]
	}
	return raw
}

@(private)
Ods_Cell_Text :: struct {
	buf:     [dynamic]u8,
	raw:     string,
	has_raw: bool,
	p_count: int,
	in_p:    bool,
	p_depth: int,
}

@(private)
ods_cell_text_reset :: #force_inline proc(t: ^Ods_Cell_Text) {
	clear(&t.buf)
	t.raw = ""
	t.has_raw = false
	t.p_count = 0
	t.in_p = false
	t.p_depth = 0
}

@(private)
ods_cell_text_str :: #force_inline proc "contextless" (t: ^Ods_Cell_Text) -> string {
	return t.raw if t.has_raw else string(t.buf[:])
}

@(private = "file", require_results)
ods_append_text_byte :: proc(t: ^Ods_Cell_Text, b: u8, mem_limit: u64) -> tape.Error {
	cur_len := u64(len(t.raw)) if t.has_raw else u64(len(t.buf))
	if cur_len >= mem_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	if t.has_raw {
		append(&t.buf, ..transmute([]u8)t.raw) or_return
		t.raw, t.has_raw = "", false
	}
	append(&t.buf, b) or_return
	return nil
}

@(private, require_results)
ods_cell_text_start :: proc(
	t: ^Ods_Cell_Text,
	xr: ^Xml_Reader,
	tok: Xml_Token,
	loc: string,
	cell_depth: int,
	scratch: ^[dynamic]u8,
	text_expanded: ^u64,
	mem_limit: u64,
	budget: tape.Budget,
) -> tape.Error {
	if !t.in_p {
		cur_depth := xr.depth + (1 if tok.self_closing else 0)
		if cur_depth == cell_depth + 1 && (loc == "p" || loc == "h") {
			if t.p_count > 0 {
				ods_append_text_byte(t, '\n', mem_limit) or_return
			}
			t.p_count += 1
			if !tok.self_closing {
				t.in_p = true
				t.p_depth = xr.depth
			}
		}
	} else if loc == "s" {
		ods_append_space_run(xml_attrs(xr), &t.raw, &t.has_raw, &t.buf, scratch, text_expanded, mem_limit, budget) or_return
	} else if loc == "tab" || loc == "line-break" {
		ods_append_text_byte(t, '\t' if loc == "tab" else '\n', mem_limit) or_return
	}
	return nil
}

@(private)
Ods_Value_Type :: enum u8 {
	None,
	Void,
	Float,
	Currency,
	Percentage,
	Boolean,
	Date,
	Time,
	String,
}

@(private = "file")
ods_parse_value_type :: proc "contextless" (s: string) -> (vt: Ods_Value_Type, ok: bool) {
	switch s {
	case "":           return .None, true
	case "void":       return .Void, true
	case "float":      return .Float, true
	case "currency":   return .Currency, true
	case "percentage": return .Percentage, true
	case "boolean":    return .Boolean, true
	case "date":       return .Date, true
	case "time":       return .Time, true
	case "string":     return .String, true
	}
	return .None, false
}

@(private)
ods_visibility_is_hidden :: #force_inline proc "contextless" (v: string) -> bool {
	return v == "collapse" || v == "filter" || v == "hidden"
}

@(private)
ods_find_attr :: proc "contextless" (attrs: []Xml_Attr, exact: string, local: string) -> (Xml_Attr, bool) {
	if a, ok := xml_find_attr(attrs, exact); ok {
		return a, true
	}
	for a in attrs {
		if xml_attr_local(a) == local {
			return a, true
		}
	}
	return {}, false
}

@(private)
Ods_Cell_Attrs :: struct {
	rep:          u64,
	vtype:        Ods_Value_Type,
	val_attr_raw: string,
	has_val_attr: bool,
	has_formula:  bool,   // `table:formula` present
	formula_raw:  string, // decoded `table:formula` text
	has_style:    bool,   // `table:style-name` present (non-date styling is dropped)
	style_name:   string, // decoded `table:style-name` (valid until the caller's next `xml_attr_value`)
	col_span:     u64,    // `table:number-columns-spanned` (1 = unmerged)
	row_span:     u64,    // `table:number-rows-spanned` (1 = unmerged)
}

@(private)
Ods_Row_Formula :: struct {
	col_lo:  u32,
	rep:     u64,
	text_lo: u32,
	text_n:  u32,
}

@(private)
Ods_Row_Comment :: struct {
	col_lo:  u32,
	rep:     u64,
	text_lo: u32,
	text_n:  u32,
}

@(private)
Ods_Row_Merge :: struct {
	col_lo:   u32,
	rep:      u64,
	col_span: u64,
	row_span: u64,
}

@(private)
Ods_Row_Link :: struct {
	col_lo:  u32,
	rep:     u64,
	text_lo: u32,
	text_n:  u32,
}

// Single-pass scan of `<table:table-cell>` attributes (preferring exact `office:` prefix over `calcext:`/other prefixes).
@(private, require_results)
ods_read_cell_attrs :: proc(
	attrs: []Xml_Attr,
	is_covered: bool,
	scratch: ^[dynamic]u8,
	val_attr_buf: ^[dynamic]u8,
	formula_buf: ^[dynamic]u8 = nil,
) -> (res: Ods_Cell_Attrs, err: tape.Error) {
	res.rep = 1
	res.col_span = 1
	res.row_span = 1
	rep_attr: Xml_Attr
	rep_rank := 0 // 0=none, 1=local, 2=exact
	vt_attr: Xml_Attr
	vt_rank := 0
	col_span_attr: Xml_Attr
	row_span_attr: Xml_Attr
	has_col_span, has_row_span := false, false
	style_attr: Xml_Attr
	has_style_attr := false
	formula_attr: Xml_Attr
	formula_rank := 0

	for a in attrs {
		loc := xml_attr_local(a)
		if loc == "number-columns-repeated" {
			if a.name == "table:number-columns-repeated" {
				rep_attr = a
				rep_rank = 2
			} else if rep_rank < 2 {
				rep_attr = a
				rep_rank = 1
			}
		} else if loc == "number-columns-spanned" {
			col_span_attr = a
			has_col_span = true
		} else if loc == "number-rows-spanned" {
			row_span_attr = a
			has_row_span = true
		} else if !is_covered {
			if loc == "value-type" {
				if a.name == "office:value-type" {
					vt_attr = a
					vt_rank = 2
				} else if vt_rank < 2 {
					vt_attr = a
					vt_rank = 1
				}
			} else if loc == "formula" {
				res.has_formula = true
				if a.name == "table:formula" {
					formula_attr = a
					formula_rank = 2
				} else if formula_rank < 2 {
					formula_attr = a
					formula_rank = 1
				}
			} else if loc == "style-name" {
				res.has_style = true
				style_attr = a
				has_style_attr = true
			}
		}
	}
	if formula_rank > 0 && formula_buf != nil {
		if !formula_attr.has_amp && !formula_attr.has_cr {
			res.formula_raw = formula_attr.raw_val
		} else {
			clear(formula_buf)
			xml_unescape_append(formula_buf, formula_attr.raw_val, false, formula_attr.has_amp) or_return
			res.formula_raw = string(formula_buf[:])
		}
	}
	// Span attributes only feed merge detection here (covered cells arrive as their own
	// elements), so an invalid span tolerates to 1 instead of failing the whole read.
	if has_col_span {
		cs := xml_attr_value(col_span_attr, scratch) or_return
		if cv, cok := parse_uint_range(cs, 1, max(u64)); cok {
			res.col_span = cv
		}
	}
	if has_row_span {
		rs := xml_attr_value(row_span_attr, scratch) or_return
		if rv, rok := parse_uint_range(rs, 1, max(u64)); rok {
			res.row_span = rv
		}
	}

	if rep_rank > 0 {
		cs := xml_attr_value(rep_attr, scratch) or_return
		c_u64, cok := parse_uint_range(cs, 1, max(u64))
		if !cok {
			return {}, fault_at(0, .Bad_Attribute)
		}
		res.rep = c_u64
	}
	if is_covered || vt_rank == 0 {
		if has_style_attr && !is_covered {
			res.style_name = xml_attr_value(style_attr, scratch) or_return
		}
		return res, nil
	}

	vs := xml_attr_value(vt_attr, scratch) or_return
	vt, vok := ods_parse_value_type(vs)
	if !vok {
		return {}, fault_at(0, .Bad_Cell)
	}
	res.vtype = vt

	exact_name, local_name := "", ""
	#partial switch vt {
	case .Float, .Currency, .Percentage:
		exact_name, local_name = "office:value", "value"
	case .Boolean:
		exact_name, local_name = "office:boolean-value", "boolean-value"
	case .Date:
		exact_name, local_name = "office:date-value", "date-value"
	case .Time:
		exact_name, local_name = "office:time-value", "time-value"
	case .String:
		exact_name, local_name = "office:string-value", "string-value"
	}
	if local_name != "" {
		if va, ok := ods_find_attr(attrs, exact_name, local_name); ok {
			if !va.has_amp && !va.has_cr {
				res.val_attr_raw = va.raw_val
			} else {
				clear(val_attr_buf)
				xml_unescape_append(val_attr_buf, va.raw_val, false, va.has_amp) or_return
				res.val_attr_raw = string(val_attr_buf[:])
			}
			res.has_val_attr = true
		}
	}
	if has_style_attr {
		res.style_name = xml_attr_value(style_attr, scratch) or_return
	}
	return res, nil
}

@(private)
ods_saturate_add_empty_rows :: #force_inline proc "contextless" (pending: ^u64, rep: u64) {
	cap_rows := u64(MAX_SHEET_ROWS) + 1
	add := min(rep, cap_rows)
	if pending^ > cap_rows - add {
		pending^ = cap_rows
	} else {
		pending^ += add
	}
}

@(private, require_results)
ods_append_space_run :: proc(
	attrs: []Xml_Attr,
	text_raw: ^string,
	text_has_raw: ^bool,
	text_buf: ^[dynamic]u8,
	scratch: ^[dynamic]u8,
	text_expanded: ^u64,
	mem_limit: u64,
	budget: tape.Budget,
) -> tape.Error {
	cnt := u64(1)
	if ca, ok := ods_find_attr(attrs, "text:c", "c"); ok {
		cs := xml_attr_value(ca, scratch) or_return
		parsed, cok := parse_uint_range(cs, 1, max(u64))
		if !cok {
			return fault_at(0, .Bad_Attribute)
		}
		cnt = parsed
	}
	if budget.expansion > 0 && (cnt > budget.expansion || text_expanded^ > budget.expansion - cnt) {
		return tape.Exceeded{at = 0, kind = .Expansion}
	}
	cur_len := u64(len(text_raw^)) if text_has_raw^ else u64(len(text_buf))
	if cnt > MAX_SPACE_REPEAT || cur_len + cnt > mem_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	text_expanded^ += cnt
	if text_has_raw^ {
		append(text_buf, ..transmute([]u8)text_raw^) or_return
		text_raw^, text_has_raw^ = "", false
	}
	old_n := len(text_buf)
	new_n := old_n + int(cnt)
	non_zero_resize(text_buf, new_n) or_return
	for k in old_n ..< new_n {
		text_buf[k] = ' '
	}
	return nil
}

@(private = "file")
ods_row_facts_bounds :: #force_no_inline proc(
	col_lo_u, col_hi_excl: u64,
	row_formulas: []Ods_Row_Formula,
	row_comments: []Ods_Row_Comment,
	row_merges: []Ods_Row_Merge,
	row_links: []Ods_Row_Link,
) -> (has_facts: bool, fact_cols: int) {
	for rf in row_formulas {
		if u64(rf.col_lo) >= u64(MAX_SHEET_COLS) { continue }
		end_c := min(u64(rf.col_lo) + min(rf.rep, u64(MAX_SHEET_COLS) - u64(rf.col_lo)), col_hi_excl)
		start_c := max(u64(rf.col_lo), col_lo_u)
		if start_c < end_c {
			has_facts = true
			rel_end := int(end_c - col_lo_u)
			if rel_end > fact_cols { fact_cols = rel_end }
		}
	}
	for rc in row_comments {
		if u64(rc.col_lo) >= u64(MAX_SHEET_COLS) { continue }
		end_c := min(u64(rc.col_lo) + min(rc.rep, u64(MAX_SHEET_COLS) - u64(rc.col_lo)), col_hi_excl)
		start_c := max(u64(rc.col_lo), col_lo_u)
		if start_c < end_c {
			has_facts = true
			rel_end := int(end_c - col_lo_u)
			if rel_end > fact_cols { fact_cols = rel_end }
		}
	}
	for rm in row_merges {
		if u64(rm.col_lo) >= u64(MAX_SHEET_COLS) { continue }
		end_c := min(u64(rm.col_lo) + min(rm.rep, u64(MAX_SHEET_COLS) - u64(rm.col_lo)), col_hi_excl)
		start_c := max(u64(rm.col_lo), col_lo_u)
		if start_c < end_c {
			has_facts = true
		}
	}
	for rl in row_links {
		if u64(rl.col_lo) >= u64(MAX_SHEET_COLS) { continue }
		end_c := min(u64(rl.col_lo) + min(rl.rep, u64(MAX_SHEET_COLS) - u64(rl.col_lo)), col_hi_excl)
		start_c := max(u64(rl.col_lo), col_lo_u)
		if start_c < end_c {
			has_facts = true
			rel_end := int(end_c - col_lo_u)
			if rel_end > fact_cols { fact_cols = rel_end }
		}
	}
	return has_facts, fact_cols
}

@(private = "file", require_results)
ods_append_row_facts :: #force_no_inline proc(
	ps: ^Parsed_Sheet,
	wb: ^Parsed_Workbook,
	num: u64,
	rnum: u32,
	col_lo_u, col_hi_excl, mem_limit: u64,
	budget: tape.Budget,
	row_formulas: []Ods_Row_Formula,
	row_comments: []Ods_Row_Comment,
	row_merges: []Ods_Row_Merge,
	row_links: []Ods_Row_Link,
) -> tape.Error {
	for rf in row_formulas {
		if u64(rf.col_lo) >= u64(MAX_SHEET_COLS) { continue }
		start_c := max(u64(rf.col_lo), col_lo_u)
		end_c := min(u64(rf.col_lo) + min(rf.rep, u64(MAX_SHEET_COLS) - u64(rf.col_lo)), col_hi_excl)
		if start_c >= end_c { continue }
		if u64(len(ps.formulas)) + (end_c - start_c) > mem_limit / size_of(Parsed_Formula) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		for cc in start_c ..< end_c {
			append(&ps.formulas, Parsed_Formula{
				row_num = rnum,
				col     = u32(cc),
				text_lo = rf.text_lo,
				text_n  = rf.text_n,
			}) or_return
		}
	}
	for rc in row_comments {
		if u64(rc.col_lo) >= u64(MAX_SHEET_COLS) { continue }
		start_c := max(u64(rc.col_lo), col_lo_u)
		end_c := min(u64(rc.col_lo) + min(rc.rep, u64(MAX_SHEET_COLS) - u64(rc.col_lo)), col_hi_excl)
		if start_c >= end_c { continue }
		if u64(len(ps.comments)) + (end_c - start_c) > mem_limit / size_of(Parsed_Comment) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		for cc in start_c ..< end_c {
			append(&ps.comments, Parsed_Comment{
				row_num = rnum,
				col     = u32(cc),
				text_lo = rc.text_lo,
				text_n  = rc.text_n,
			}) or_return
		}
	}
	for rm in row_merges {
		if u64(rm.col_lo) >= u64(MAX_SHEET_COLS) { continue }
		start_c := max(u64(rm.col_lo), col_lo_u)
		end_c := min(u64(rm.col_lo) + min(rm.rep, u64(MAX_SHEET_COLS) - u64(rm.col_lo)), col_hi_excl)
		if start_c >= end_c { continue }
		if u64(len(ps.merges)) + (end_c - start_c) > mem_limit / size_of(Parsed_Merge) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		r_add := min(rm.row_span - 1 if rm.row_span > 1 else u64(0), u64(MAX_SHEET_ROWS) - num)
		r_hi := u32(num + r_add)
		c_span_m1 := rm.col_span - 1 if rm.col_span > 1 else u64(0)
		for cc in start_c ..< end_c {
			c_add := min(c_span_m1, u64(MAX_SHEET_COLS - 1) - cc)
			c_hi := u32(cc + c_add)
			rbuf: [64]u8
			l1 := col_index_to_letters(int(cc), rbuf[:8])
			k := len(l1)
			k += spell.put_i64(raw_data(rbuf[k:]), i64(rnum))
			rbuf[k] = ':'
			k += 1
			l2 := col_index_to_letters(int(c_hi), rbuf[k:k + 8])
			k += len(l2)
			k += spell.put_i64(raw_data(rbuf[k:]), i64(r_hi))
			ref_lo, ref_n := wb_intern(wb, string(rbuf[:k]), budget) or_return
			append(&ps.merges, Parsed_Merge{
				row_lo = rnum,
				row_hi = r_hi,
				col_lo = u32(cc),
				col_hi = c_hi,
				ref_lo = ref_lo,
				ref_n  = ref_n,
			}) or_return
		}
	}
	for rl in row_links {
		if u64(rl.col_lo) >= u64(MAX_SHEET_COLS) { continue }
		start_c := max(u64(rl.col_lo), col_lo_u)
		end_c := min(u64(rl.col_lo) + min(rl.rep, u64(MAX_SHEET_COLS) - u64(rl.col_lo)), col_hi_excl)
		if start_c >= end_c { continue }
		if u64(len(ps.links)) + (end_c - start_c) > mem_limit / size_of(Parsed_Link) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		for cc in start_c ..< end_c {
			append(&ps.links, Parsed_Link{
				row_num = rnum,
				col     = u32(cc),
				text_lo = rl.text_lo,
				text_n  = rl.text_n,
			}) or_return
		}
	}
	return nil
}

@(private, require_results)
ods_flush_row :: proc(
	ps: ^Parsed_Sheet,
	row_cells: []Cell,
	row_rep: u64,
	pending_blanks: ^Pending_Blank_Queue,
	no_header: bool,
	node_cell_cap: u64,
	mem_limit: u64,
	total_cells: ^u64,
	budget: tape.Budget,
	steps: ^u64,
	step_limit: u64,
	cur_num: u64,
	row_hidden: bool,
	wb: ^Parsed_Workbook,
	row_formulas: []Ods_Row_Formula = nil,
	row_comments: []Ods_Row_Comment = nil,
	row_merges: []Ods_Row_Merge = nil,
	row_links: []Ods_Row_Link = nil,
) -> tape.Error {
	has_col_bounds := ps.col_offset > 0 || ps.col_limit > 0
	col_lo_u := u64(ps.col_offset)
	col_hi_excl := min(col_lo_u + u64(ps.col_limit), u64(MAX_SHEET_COLS)) if ps.col_limit > 0 else u64(MAX_SHEET_COLS)
	cells_slice := row_cells
	if has_col_bounds {
		lo_i := min(int(col_lo_u), len(row_cells))
		hi_i := min(int(col_hi_excl), len(row_cells))
		cells_slice = row_cells[lo_i:hi_i]
	}

	trim_n := len(cells_slice)
	for trim_n > 0 && cells_slice[trim_n - 1].kind == .Empty {
		trim_n -= 1
	}
	has_facts := false
	fact_cols := 0
	if len(row_formulas) > 0 || len(row_comments) > 0 || len(row_merges) > 0 || len(row_links) > 0 {
		has_facts, fact_cols = ods_row_facts_bounds(col_lo_u, col_hi_excl, row_formulas, row_comments, row_merges, row_links)
	}
	if trim_n == 0 && !has_facts {
		if len(ps.rows) > 0 || no_header {
			pending_blanks_push(pending_blanks, u64(len(ps.rows)), cur_num, row_rep, row_hidden, ps.max_cols, no_header, node_cell_cap, total_cells^, budget) or_return
		} else if row_hidden {
			wb.has_hidden_blanks = true
		}
		return nil
	}
	// If a row carries uncached formula(s) or comment(s) with no non-empty values, preserve the row
	// (and in headerless mode keep cells up to the furthest fact column so `.@formula`/`.@comment` attach).
	eff_trim := trim_n
	if no_header && fact_cols > eff_trim {
		eff_trim = fact_cols
	}

	flush_pending_blank_runs(ps, pending_blanks, max(eff_trim, 1), no_header, node_cell_cap, total_cells, budget, steps, step_limit) or_return
	if row_rep > u64(MAX_SHEET_ROWS) || u64(len(ps.rows)) + row_rep > u64(MAX_SHEET_ROWS) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if eff_trim > 0 && (total_cells^ > node_cell_cap || row_rep > (node_cell_cap - total_cells^) / u64(eff_trim)) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	new_rows := u64(len(ps.rows)) + row_rep
	new_cells := u64(len(ps.cells)) + row_rep * u64(eff_trim)
	if new_rows * size_of(Parsed_Row) > mem_limit || new_cells * size_of(Cell) > mem_limit - new_rows * size_of(Parsed_Row) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	if step_limit > 0 {
		bump_steps(steps, step_limit, row_rep) or_return
	}
	if row_rep > 1 {
		reserve(&ps.cells, int(new_cells)) or_return
		reserve(&ps.rows, int(new_rows)) or_return
	}
	for rep_i in 0 ..< int(row_rep) {
		cell_lo := u32(len(ps.cells))
		if trim_n > 0 {
			append(&ps.cells, ..cells_slice[:trim_n]) or_return
		}
		for _ in trim_n ..< eff_trim {
			append(&ps.cells, Cell{kind = .Empty}) or_return
		}
		num := cur_num + u64(rep_i)
		rnum := u32(min(num, u64(max(u32))))
		append(&ps.rows, Parsed_Row{cell_lo = cell_lo, cell_n = u32(eff_trim), row_num = rnum, hidden = row_hidden}) or_return
		total_cells^ += u64(eff_trim)

		if has_facts && num <= u64(MAX_SHEET_ROWS) {
			ods_append_row_facts(ps, wb, num, rnum, col_lo_u, col_hi_excl, mem_limit, budget, row_formulas, row_comments, row_merges, row_links) or_return
		}
	}
	if row_hidden {
		ps.has_hidden_rows = true
	}
	if eff_trim > ps.max_cols {
		ps.max_cols = eff_trim
	}
	return nil
}

@(private, require_results)
ods_append_cell :: proc(
	row_cells: ^[dynamic]Cell,
	pending_empty: ^u64,
	cell: Cell,
	rep: u64,
	node_cell_cap: u64,
	total_cells: u64,
	budget: tape.Budget,
) -> tape.Error {
	if cell.kind == .Empty {
		cap_cols := u64(MAX_SHEET_COLS) + 1
		add := min(rep, cap_cols)
		if pending_empty^ > cap_cols - add {
			pending_empty^ = cap_cols
		} else {
			pending_empty^ += add
		}
		return nil
	}
	if pending_empty^ > u64(MAX_SHEET_COLS) || rep > u64(MAX_SHEET_COLS) || u64(len(row_cells)) + pending_empty^ + rep > u64(MAX_SHEET_COLS) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	need_cols := u64(len(row_cells)) + pending_empty^ + rep
	if budget.memory > 0 && need_cols * size_of(Cell) > budget.memory {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	if need_cols > node_cell_cap || total_cells > node_cell_cap || need_cols > node_cell_cap - total_cells {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if pending_empty^ > 0 {
		old_n := len(row_cells)
		new_n := old_n + int(pending_empty^)
		non_zero_resize(row_cells, new_n) or_return
		for k in old_n ..< new_n {
			row_cells[k] = {kind = .Empty}
		}
		pending_empty^ = 0
	}
	if rep == 1 {
		append(row_cells, cell) or_return
	} else {
		old_n := len(row_cells)
		new_n := old_n + int(rep)
		non_zero_resize(row_cells, new_n) or_return
		for k in old_n ..< new_n {
			row_cells[k] = cell
		}
	}
	return nil
}

@(private, require_results)
ods_finish_cell :: proc(
	wb: ^Parsed_Workbook,
	vtype: Ods_Value_Type,
	val_attr: string,
	has_val_attr: bool,
	text_val: string,
	has_p: bool,
	budget: tape.Budget,
) -> (cell: Cell, err: tape.Error) {
	switch vtype {
	case .None, .Void:
		if has_p && len(text_val) > 0 {
			lo, n := wb_intern(wb, text_val, budget) or_return
			return cell_str(lo, n), nil
		}
		return {kind = .Empty}, nil

	case .Float, .Currency, .Percentage:
		raw := val_attr if has_val_attr else text_val
		if len(raw) == 0 {
			return {kind = .Empty}, nil
		}
		c, ok := parse_sheet_number(raw)
		if !ok {
			return {}, fault_at(0, .Bad_Cell)
		}
		return c, nil

	case .Boolean:
		raw := val_attr if has_val_attr else text_val
		if len(raw) == 0 {
			return {kind = .Empty}, nil
		}
		if raw == "true" || raw == "TRUE" || raw == "1" {
			return cell_bool(true), nil
		}
		if raw == "false" || raw == "FALSE" || raw == "0" {
			return cell_bool(false), nil
		}
		return {}, fault_at(0, .Bad_Cell)

	case .Date:
		raw := val_attr if has_val_attr else text_val
		if len(raw) == 0 && !has_val_attr && !has_p {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, raw, budget) or_return
		// Only the machine `office:date-value` is trustworthy ISO text; display text stays a plain string.
		if has_val_attr {
			if dk := iso_date_kind_of(raw); dk != .None {
				wb.has_dates = true
				return cell_date_str(lo, n, dk), nil
			}
		}
		return cell_str(lo, n), nil

	case .Time:
		raw := val_attr if has_val_attr else text_val
		if len(raw) == 0 && !has_val_attr && !has_p {
			return {kind = .Empty}, nil
		}
		if has_val_attr {
			tbuf: [64]u8 = ---
			norm, tod, ok := ods_format_time_value(raw, &tbuf)
			out_str := norm if ok else raw
			lo, n := wb_intern(wb, out_str, budget) or_return
			if tod || is_iso_time_of_day(out_str) {
				wb.has_dates = true
				return cell_date_str(lo, n, .Local_Time), nil
			}
			return cell_str(lo, n), nil
		}
		lo, n := wb_intern(wb, raw, budget) or_return
		return cell_str(lo, n), nil

	case .String:
		raw := val_attr if has_val_attr else text_val
		if !has_val_attr && !has_p {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, raw, budget) or_return
		return cell_str(lo, n), nil
	}
	return {}, fault_at(0, .Bad_Cell)
}
