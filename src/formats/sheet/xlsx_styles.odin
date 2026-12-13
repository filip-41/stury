package sheet

import "base:runtime"
import "core:fmt"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Office Open XML (`.xlsx`) styles (`xl/styles.xml`) date/time number-format parser
// and Excel serial number -> ISO-8601 formatter.

@(private)
Xlsx_Date_Kind :: enum u8 {
	None,
	Date,
	Time,
	DateTime,
	Elapsed, // `[h]`/`[m]`/`[s]` cumulative duration (not a time of day; never wraps modulo 24h)
}

@(private)
Xlsx_Styles :: struct {
	xf_kinds:   [dynamic]Xlsx_Date_Kind,
	// Parallel to `xf_kinds`: the xf carries a non-default, non-date component (a non-General
	// non-date number format, or a non-zero font/fill/border id) that a value-only write drops.
	// A bare duplicate of the default xf (all ids zero) at index > 0 is not styled, and pure date xfs are spelled.
	xf_styled:  [dynamic]bool,
	date_1904:  bool,
}

@(private)
xlsx_styles_destroy :: proc(st: ^Xlsx_Styles) {
	if st == nil {
		return
	}
	delete(st.xf_kinds)
	delete(st.xf_styled)
	st^ = {}
}

@(private = "file")
xlsx_classify_builtin_numfmt :: proc "contextless" (id: u64) -> Xlsx_Date_Kind {
	switch id {
	case 14 ..= 17, 27 ..= 36, 50 ..= 58:
		return .Date
	case 18 ..= 21, 45, 47:
		return .Time
	case 22:
		return .DateTime
	case 46: // `[h]:mm:ss`
		return .Elapsed
	}
	return .None
}

// Classifies an OOXML custom `formatCode` string (first section before `;`) as Date, Time, DateTime, or None.
@(private = "file")
xlsx_classify_format_code :: proc "contextless" (code: string) -> Xlsx_Date_Kind {
	has_date := false
	has_time := false
	has_elapsed := false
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
					has_elapsed = true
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
	if has_elapsed {
		return .Elapsed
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
						if _, exists := custom[id_val]; !exists && len(custom) >= 4096 {
							return false, tape.Exceeded{at = 0, kind = .Memory}
						}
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
				num_fmt_id := u64(0)
				if id_attr, has_id := xml_find_attr(attrs, "numFmtId"); has_id {
					id_s := xml_attr_value(id_attr, &scratch) or_return
					if id_val, ok := parse_uint_range(id_s, 0, u64(max(u32))); ok {
						num_fmt_id = id_val
						if ck, has_c := custom[id_val]; has_c {
							kind = ck
						} else {
							kind = xlsx_classify_builtin_numfmt(id_val)
						}
					}
				}
				non_default_id :: proc(attrs: []Xml_Attr, scratch: ^[dynamic]u8, name: string) -> (non_default: bool, err: tape.Error) {
					if a, has := xml_find_attr(attrs, name); has {
						s := xml_attr_value(a, scratch) or_return
						if v, ok := parse_uint_range(s, 0, u64(max(u32))); ok && v != 0 {
							return true, nil
						}
					}
					return false, nil
				}
				has_font := non_default_id(attrs, &scratch, "fontId") or_return
				has_fill := non_default_id(attrs, &scratch, "fillId") or_return
				has_border := non_default_id(attrs, &scratch, "borderId") or_return
				styled := (kind == .None && num_fmt_id != 0) || has_font || has_fill || has_border
				if len(st.xf_kinds) >= 65_536 {
					return false, tape.Exceeded{at = 0, kind = .Memory}
				}
				append(&st.xf_kinds, kind) or_return
				append(&st.xf_styled, styled) or_return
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

// Appends a trimmed `.frac` suffix for `rem_micros` (0..1e6, microsecond precision — float
// serials cannot reliably carry finer digits) to `text` in `buf`; unchanged when zero.
@(private = "file")
append_serial_frac :: proc(buf: ^[64]u8, text: string, rem_micros: i64) -> string {
	if rem_micros <= 0 {
		return text
	}
	digits: [6]u8
	v := rem_micros
	for i := 5; i >= 0; i -= 1 {
		digits[i] = '0' + u8(v % 10)
		v /= 10
	}
	end := 6
	for end > 0 && digits[end - 1] == '0' {
		end -= 1
	}
	k := len(text)
	if end == 0 || k + 1 + end > len(buf^) {
		return text
	}
	buf[k] = '.'
	k += 1
	copy(buf[k:], digits[:end])
	k += end
	return string(buf[:k])
}

// Formats an Excel serial as ISO-8601 text (or a cumulative `H:MM:SS` duration for elapsed
// `[h]:mm:ss` formats) and reports the native tape date kind the text carries (`.None` for elapsed
// durations of 24h or more and for the fictitious 1900-02-29, which no calendar accepts).
// Elapsed durations below 24h are zero-padded `HH:MM:SS` so the `.Local_Time` tag round-trips
// through the strict writer-side time parser. Fractional seconds are emitted (trimmed) when the
// serial carries them instead of being truncated. Limitation: `[m]`/`[s]` elapsed formats are
// classified `Elapsed` too but still render as `H:MM:SS` total hours/minutes — the cumulative
// unit of the source format is not preserved.
@(private)
xlsx_format_serial_date :: proc(serial: f64, kind: Xlsx_Date_Kind, date_1904: bool, buf: ^[64]u8) -> (text: string, dk: tape.Date_Kind, ok: bool) {
	if kind == .None || math.is_nan(serial) || math.is_inf(serial, 0) || serial < 0 || serial >= 2958466.0 {
		return "", .None, false
	}
	days := i64(0)
	frac := serial
	if kind != .Elapsed {
		days = i64(math.floor(serial))
		frac = serial - f64(days)
	}
	total_frac_secs := frac * 86400.0
	whole_secs := i64(math.floor(total_frac_secs))
	rem_micros := i64(math.round((total_frac_secs - f64(whole_secs)) * 1e6))
	if rem_micros >= 1_000_000 {
		whole_secs += 1
		rem_micros -= 1_000_000
	}
	if kind != .Elapsed && whole_secs >= 86400 {
		whole_secs -= 86400
		days += 1
	}
	hh := whole_secs / 3600
	mm := (whole_secs % 3600) / 60
	ss := whole_secs % 60
	if kind == .Elapsed {
		lt24 := whole_secs < 86400
		text = fmt.bprintf(buf[:], "%02d:%02d:%02d", hh, mm, ss) if lt24 else fmt.bprintf(buf[:], "%d:%02d:%02d", hh, mm, ss)
		return append_serial_frac(buf, text, rem_micros), tape.Date_Kind.Local_Time if lt24 else .None, true
	}

	if kind == .Time {
		ttext := fmt.bprintf(buf[:], "%02d:%02d:%02d", hh, mm, ss)
		return append_serial_frac(buf, ttext, rem_micros), .Local_Time, true
	}

	y, mon, day: i64
	fictitious := false
	if date_1904 {
		y, mon, day = spell.civil_from_days_i64(days - 24107)
	} else {
		if days < 1 {
			return "", .None, false
		}
		if days == 60 {
			y, mon, day = 1900, 2, 29
			fictitious = true
		} else {
			unix_days := days - 25568 if days < 60 else days - 25569
			y, mon, day = spell.civil_from_days_i64(unix_days)
		}
	}
	if y < 0 || y > 9999 {
		return "", .None, false
	}
	if kind == .DateTime || whole_secs > 0 || rem_micros > 0 {
		dk = tape.Date_Kind.None if fictitious else .Local_Datetime
		dtext := fmt.bprintf(buf[:], "%04d-%02d-%02dT%02d:%02d:%02d", y, mon, day, hh, mm, ss)
		return append_serial_frac(buf, dtext, rem_micros), dk, true
	}
	dk = tape.Date_Kind.None if fictitious else .Local_Date
	return fmt.bprintf(buf[:], "%04d-%02d-%02d", y, mon, day), dk, true
}
