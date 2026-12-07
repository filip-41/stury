package sheet

import "base:runtime"
import "core:fmt"
import "core:math"
import "stury:lib/core/tape"

// Office Open XML (`.xlsx`) styles (`xl/styles.xml`) date/time number-format parser
// and Excel serial number -> ISO-8601 formatter.

@(private)
Xlsx_Date_Kind :: enum u8 {
	None,
	Date,
	Time,
	DateTime,
}

@(private)
Xlsx_Styles :: struct {
	xf_kinds:  [dynamic]Xlsx_Date_Kind,
	date_1904: bool,
}

@(private)
xlsx_styles_destroy :: proc(st: ^Xlsx_Styles) {
	if st == nil {
		return
	}
	delete(st.xf_kinds)
	st^ = {}
}

@(private = "file")
xlsx_classify_builtin_numfmt :: proc "contextless" (id: u64) -> Xlsx_Date_Kind {
	switch id {
	case 14 ..= 17, 27 ..= 36, 50 ..= 58:
		return .Date
	case 18 ..= 21, 45 ..= 47:
		return .Time
	case 22:
		return .DateTime
	}
	return .None
}

// Classifies an OOXML custom `formatCode` string (first section before `;`) as Date, Time, DateTime, or None.
@(private = "file")
xlsx_classify_format_code :: proc "contextless" (code: string) -> Xlsx_Date_Kind {
	has_date := false
	has_time := false
	has_mmm := false
	i := 0
	for i < len(code) {
		c := code[i]
		if c == ';' {
			break
		}
		if c == '"' {
			i += 1
			for i < len(code) && code[i] != '"' {
				i += 1
			}
			if i < len(code) {
				i += 1
			}
			continue
		}
		if c == '\\' || c == '_' || c == '*' {
			i += 2
			continue
		}
		if c == '[' {
			j := i + 1
			for j < len(code) && code[j] != ']' {
				j += 1
			}
			inner := code[i + 1:j]
			if len(inner) > 0 && inner[0] != '$' {
				// Elapsed duration tokens `[h]`, `[m]`, `[s]` (case-insensitive).
				all_t := true
				for k in 0 ..< len(inner) {
					b := inner[k] | 0x20
					if b != 'h' && b != 'm' && b != 's' {
						all_t = false
						break
					}
				}
				if all_t {
					has_time = true
				}
			}
			i = j + 1 if j < len(code) else len(code)
			continue
		}
		lc := c | 0x20
		switch lc {
		case 'y', 'd':
			has_date = true
		case 'h', 's':
			has_time = true
		case 'm':
			run := 0
			for i + run < len(code) && (code[i + run] | 0x20) == 'm' {
				run += 1
			}
			if run >= 3 {
				has_mmm = true
			}
			i += run
			continue
		case 'a':
			// Check `am/pm` or `a/p`.
			if i + 4 < len(code) && (code[i + 1] | 0x20) == 'm' && code[i + 2] == '/' && (code[i + 3] | 0x20) == 'p' && (code[i + 4] | 0x20) == 'm' {
				has_time = true
				i += 5
				continue
			}
			if i + 2 < len(code) && code[i + 1] == '/' && (code[i + 2] | 0x20) == 'p' {
				has_time = true
				i += 3
				continue
			}
		}
		i += 1
	}
	if has_mmm && !has_date {
		has_date = true
	}
	if has_date && has_time {
		return .DateTime
	}
	if has_date {
		return .Date
	}
	if has_time {
		return .Time
	}
	return .None
}

@(private, require_results)
xlsx_parse_styles_xml :: proc(
	xml_bytes: []u8,
	st: ^Xlsx_Styles,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	custom := make(map[u64]Xlsx_Date_Kind, 16, allocator)
	defer delete(custom)

	in_num_fmts := false
	num_fmts_depth := 0
	in_cell_xfs := false
	cell_xfs_depth := 0

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_local_name(tok.name)
			if !in_num_fmts && !in_cell_xfs {
				if loc == "numFmts" && !tok.self_closing && xr.depth == 2 {
					in_num_fmts = true
					num_fmts_depth = xr.depth
				} else if loc == "cellXfs" && !tok.self_closing && xr.depth == 2 {
					in_cell_xfs = true
					cell_xfs_depth = xr.depth
				}
			} else if in_num_fmts && loc == "numFmt" {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if cur_depth != num_fmts_depth + 1 {
					continue
				}
				attrs := xml_attrs(&xr)
				id_attr, has_id := xml_find_attr(attrs, "numFmtId")
				code_attr, has_code := xml_find_attr(attrs, "formatCode")
				if has_id && has_code {
					id_s := xml_attr_value(id_attr, &scratch) or_return
					if id_val, ok := parse_uint_range(id_s, 0, u64(max(u32))); ok {
						code_s := xml_attr_value(code_attr, &scratch) or_return
						custom[id_val] = xlsx_classify_format_code(code_s)
					}
				}
			} else if in_cell_xfs && loc == "xf" {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if cur_depth != cell_xfs_depth + 1 {
					continue
				}
				attrs := xml_attrs(&xr)
				kind := Xlsx_Date_Kind.None
				if id_attr, has_id := xml_find_attr(attrs, "numFmtId"); has_id {
					id_s := xml_attr_value(id_attr, &scratch) or_return
					if id_val, ok := parse_uint_range(id_s, 0, u64(max(u32))); ok {
						if ck, has_c := custom[id_val]; has_c {
							kind = ck
						} else {
							kind = xlsx_classify_builtin_numfmt(id_val)
						}
					}
				}
				append(&st.xf_kinds, kind) or_return
			}
		case .End_Elem:
			if in_num_fmts && xr.depth < num_fmts_depth {
				in_num_fmts = false
			}
			if in_cell_xfs && xr.depth < cell_xfs_depth {
				in_cell_xfs = false
			}
		}
	}
}

// Howard Hinnant's civil-from-days conversion: days since 1970-01-01 -> (year, month 1..12, day 1..31).
@(private = "file")
civil_from_days :: proc "contextless" (z: i64) -> (y: i64, m, d: u32) {
	zz := z + 719468
	era := (zz if zz >= 0 else zz - 146096) / 146097
	doe := u64(zz - era * 146097)
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	yr := i64(yoe) + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := doy - (153 * mp + 2) / 5 + 1
	mon := mp + 3 if mp < 10 else mp - 9
	if mon <= 2 {
		yr += 1
	}
	return yr, u32(mon), u32(day)
}

@(private)
xlsx_format_serial_date :: proc(serial: f64, kind: Xlsx_Date_Kind, date_1904: bool, buf: ^[64]u8) -> (text: string, ok: bool) {
	if kind == .None || math.is_nan(serial) || math.is_inf(serial, 0) || serial < 0 || serial > 2958465.99999 {
		return "", false
	}
	days := i64(math.floor(serial))
	frac := serial - f64(days)
	total_secs := i64(math.round(frac * 86400.0))
	if total_secs >= 86400 {
		total_secs -= 86400
		days += 1
	}
	hh := total_secs / 3600
	mm := (total_secs % 3600) / 60
	ss := total_secs % 60

	if kind == .Time {
		return fmt.bprintf(buf[:], "%02d:%02d:%02d", hh, mm, ss), true
	}

	y: i64
	mon, day: u32
	if date_1904 {
		y, mon, day = civil_from_days(days - 24107)
	} else {
		if days < 1 {
			return "", false
		}
		if days == 60 {
			y, mon, day = 1900, 2, 29
		} else {
			unix_days := days - 25568 if days < 60 else days - 25569
			y, mon, day = civil_from_days(unix_days)
		}
	}
	if y < 0 || y > 9999 {
		return "", false
	}
	if kind == .DateTime || total_secs > 0 {
		return fmt.bprintf(buf[:], "%04d-%02d-%02dT%02d:%02d:%02d", y, mon, day, hh, mm, ss), true
	}
	return fmt.bprintf(buf[:], "%04d-%02d-%02d", y, mon, day), true
}
