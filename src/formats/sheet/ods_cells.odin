package sheet

import "stury:lib/core/tape"

// OpenDocument Spreadsheet (`.ods`) cell attribute decoding, value parsing,
// space-repeat expansion, and bounded row/column repeat flushing.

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
}

// Single-pass scan of `<table:table-cell>` attributes (preferring exact `office:` prefix over `calcext:`/other prefixes).
@(private, require_results)
ods_read_cell_attrs :: proc(
	attrs: []Xml_Attr,
	is_covered: bool,
	scratch: ^[dynamic]u8,
	val_attr_buf: ^[dynamic]u8,
) -> (res: Ods_Cell_Attrs, err: tape.Error) {
	res.rep = 1
	rep_attr: Xml_Attr
	rep_rank := 0 // 0=none, 1=local, 2=exact
	vt_attr: Xml_Attr
	vt_rank := 0

	for a in attrs {
		if a.name == "table:number-columns-repeated" {
			rep_attr = a
			rep_rank = 2
		} else if rep_rank < 2 && xml_attr_local(a) == "number-columns-repeated" {
			rep_attr = a
			rep_rank = 1
		}
		if !is_covered {
			if a.name == "office:value-type" {
				vt_attr = a
				vt_rank = 2
			} else if vt_rank < 2 && xml_attr_local(a) == "value-type" {
				vt_attr = a
				vt_rank = 1
			}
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

@(private, require_results)
ods_flush_row :: proc(
	ps: ^Parsed_Sheet,
	row_cells: []Cell,
	row_rep: u64,
	pending_empty_rows: ^u64,
	no_header: bool,
	node_cell_cap: u64,
	mem_limit: u64,
	total_cells: ^u64,
	budget: tape.Budget,
	steps: ^u64,
	step_limit: u64,
) -> tape.Error {
	trim_n := len(row_cells)
	for trim_n > 0 && row_cells[trim_n - 1].kind == .Empty {
		trim_n -= 1
	}
	if trim_n == 0 {
		if len(ps.rows) > 0 || no_header {
			ods_saturate_add_empty_rows(pending_empty_rows, row_rep)
		}
		return nil
	}
	flush_pending_empty_rows(ps, pending_empty_rows, trim_n, no_header, node_cell_cap, total_cells, budget, steps, step_limit) or_return
	if row_rep > u64(MAX_SHEET_ROWS) || u64(len(ps.rows)) + row_rep > u64(MAX_SHEET_ROWS) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if total_cells^ > node_cell_cap || row_rep > (node_cell_cap - total_cells^) / u64(trim_n) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	new_rows := u64(len(ps.rows)) + row_rep
	new_cells := u64(len(ps.cells)) + row_rep * u64(trim_n)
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
	for _ in 0 ..< int(row_rep) {
		cell_lo := u32(len(ps.cells))
		append(&ps.cells, ..row_cells[:trim_n]) or_return
		append(&ps.rows, Parsed_Row{cell_lo = cell_lo, cell_n = u32(trim_n)}) or_return
		total_cells^ += u64(trim_n)
	}
	if trim_n > ps.max_cols {
		ps.max_cols = trim_n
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
		if pending_empty^ > u64(MAX_SHEET_COLS) + 1 - min(rep, u64(MAX_SHEET_COLS) + 1) {
			pending_empty^ = u64(MAX_SHEET_COLS) + 1
		} else {
			pending_empty^ += rep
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
		return cell_str(lo, n), nil

	case .Time:
		raw := val_attr if has_val_attr else text_val
		if len(raw) == 0 && !has_val_attr && !has_p {
			return {kind = .Empty}, nil
		}
		tbuf: [64]u8 = ---
		norm, ok := ods_format_time_value(raw, &tbuf)
		out_str := norm if ok else raw
		lo, n := wb_intern(wb, out_str, budget) or_return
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

// Normalizes an ODF ISO-8601 time-of-day duration `PT[H]H[M]M[S[.frac]]S` (with `0 <= H <= 23`,
// `0 <= M <= 59`, `0 <= S <= 59`) to `HH:MM:SS` or `HH:MM:SS.frac` (trimming trailing fractional zeros).
// Returns `false` for negative, day-bearing, elapsed (>= 24h), or non-duration values so callers fall back to raw.
@(private = "file", require_results)
ods_format_time_value :: proc "contextless" (raw: string, buf: ^[64]u8) -> (string, bool) #no_bounds_check {
	n := len(raw)
	if n < 4 || raw[0] != 'P' || raw[1] != 'T' {
		return "", false
	}
	p := 2
	h, mi, sec := 0, 0, 0
	seen_h, seen_m, seen_s := false, false, false
	has_any := false
	frac_lo, frac_hi := 0, 0

	for p < n {
		d_start := p
		val := 0
		for p < n && raw[p] >= '0' && raw[p] <= '9' {
			if val > 999 {
				return "", false
			}
			val = val * 10 + int(raw[p] - '0')
			p += 1
		}
		if p == d_start || p >= n {
			return "", false
		}
		if raw[p] == '.' {
			if seen_s {
				return "", false
			}
			p += 1
			frac_lo = p
			for p < n && raw[p] >= '0' && raw[p] <= '9' {
				p += 1
			}
			frac_hi = p
			if frac_hi == frac_lo || p >= n || raw[p] != 'S' || p + 1 != n {
				return "", false
			}
			sec = val
			seen_s = true
			has_any = true
			p += 1
			break
		}
		switch raw[p] {
		case 'H':
			if seen_h || seen_m || seen_s {
				return "", false
			}
			h = val
			seen_h = true
			has_any = true
		case 'M':
			if seen_m || seen_s {
				return "", false
			}
			mi = val
			seen_m = true
			has_any = true
		case 'S':
			if seen_s {
				return "", false
			}
			sec = val
			seen_s = true
			has_any = true
		case:
			return "", false
		}
		p += 1
	}

	if !has_any || p != n || h < 0 || h > 23 || mi < 0 || mi > 59 || sec < 0 || sec > 59 {
		return "", false
	}
	for frac_hi > frac_lo && raw[frac_hi - 1] == '0' {
		frac_hi -= 1
	}
	frac_len := frac_hi - frac_lo
	need := 8 + (1 + frac_len if frac_len > 0 else 0)
	if need > len(buf^) {
		return "", false
	}
	buf[0] = '0' + u8(h / 10)
	buf[1] = '0' + u8(h % 10)
	buf[2] = ':'
	buf[3] = '0' + u8(mi / 10)
	buf[4] = '0' + u8(mi % 10)
	buf[5] = ':'
	buf[6] = '0' + u8(sec / 10)
	buf[7] = '0' + u8(sec % 10)
	if frac_len > 0 {
		buf[8] = '.'
		copy(buf[9:], raw[frac_lo:frac_hi])
	}
	return string(buf[:need]), true
}
