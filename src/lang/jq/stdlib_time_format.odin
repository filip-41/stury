package jq

import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/query"

// strftime in the C locale as glibc writes it.

@(private = "file")
Layout :: struct {
	civil: Civil,
	zone:  Zone,
	secs:  i64,
	limit: int, // the output length at which a format fails, which bounds the work of a width
}

@(private = "file")
Spec :: struct {
	pad:         u8,
	width:       int,
	upper, flip: bool,
}

@(private = "file")
Flip :: enum u8 { None, Upper, Lower }

format_time :: proc(h: ^query.Heap, tm, format: query.Value, zones: Zones, local: bool) -> (res: query.Value, status: query.Status) {
	// glibc names the zone of a time timegm settles GMT.
	lay := Layout{zone = {name = "GMT"}}
	if query.is_number(tm) {
		at := instant_of(h, tm, zones, local) or_return
		lay = {civil = at.civil, zone = at.zone if local else lay.zone, secs = at.secs}
	} else if query.type_of(tm) != .Array {
		return query.NULL, query.fail_time(h, .Types, .Datetime, tm)
	}
	if !query.is_text(format) {
		return query.NULL, query.fail_time(h, .Types, .Format, format)
	}
	if !query.is_number(tm) {
		c, ok := civil_of_array(h, tm) or_return
		if !ok {
			return query.NULL, query.fail_time(h, .Types, .Datetime, tm)
		}
		if local {
			t, z, found := local_instant(zones, c)
			if !found {
				return query.NULL, query.fail_time(h, .Types, .Datetime, tm)
			}
			lay.zone, lay.secs = z, t
			lay.civil, _ = civil_of_seconds(t + z.offset)
		} else {
			lay.civil = c
			if t, normal := civil_normalize(&lay.civil); normal {
				lay.secs = t
			} else {
				lay.civil = c
			}
		}
	}
	f := time_c_str(query.text_of(format))
	lay.limit = len(f) + 100
	out := make([dynamic]u8, query.heap_allocator(h))
	defer delete(out)
	if !write_conversions(&out, f, &lay) {
		return query.NULL, query.fail_memory(h)
	}
	if (len(out) == 0 && len(f) > 0) || len(out) >= lay.limit {
		return query.NULL, query.fail_time(h, .Range, .Failure, format)
	}
	return query.text_value(h, string(out[:]))
}

@(private = "file")
write_conversions :: proc(out: ^[dynamic]u8, f: string, lay: ^Layout) -> bool {
	for i := 0; i < len(f) && len(out) < lay.limit; {
		if f[i] != '%' {
			if _, err := append(out, f[i]); err != nil {
				return false
			}
			i += 1
			continue
		}
		spec: Spec
		j := i + 1
		flags: for ; j < len(f); j += 1 {
			switch f[j] {
			case '_', '-', '0': spec.pad = f[j]
			case '^':           spec.upper = true
			case '#':           spec.flip = true
			case:               break flags
			}
		}
		for ; j < len(f) && '0' <= f[j] && f[j] <= '9'; j += 1 {
			spec.width = min(spec.width * 10 + int(f[j] - '0'), lay.limit)
		}
		modifier: u8
		if j < len(f) && (f[j] == 'E' || f[j] == 'O') {
			modifier = f[j]
			j += 1
		}
		if j < len(f) {
			handled, ok := convert(out, f[j], modifier, spec, lay)
			if !ok {
				return false
			}
			if !handled {
				if _, err := append(out, f[i:min(j + 1, len(f))]); err != nil {
					return false
				}
			}
		} else {
			if _, err := append(out, f[i:]); err != nil {
				return false
			}
		}
		i = j + 1
	}
	return true
}

@(private = "file")
convert :: proc(out: ^[dynamic]u8, letter, modifier: u8, spec: Spec, lay: ^Layout) -> (handled: bool, ok: bool) {
	if !time_valid_modifier(modifier, letter) {
		return false, true
	}
	c := lay.civil
	hour12 := c.hour % 12 if c.hour % 12 != 0 else 12
	switch letter {
	case '%':      return true, put_text(out, "%", spec)
	case 'a':      return true, put_text(out, TIME_WEEKDAYS[c.wday][:3] if 0 <= c.wday && c.wday < 7 else "?", spec, .Upper)
	case 'A':      return true, put_text(out, TIME_WEEKDAYS[c.wday] if 0 <= c.wday && c.wday < 7 else "?", spec, .Upper)
	case 'b', 'h': return true, put_text(out, TIME_MONTHS[c.mon][:3] if 0 <= c.mon && c.mon < 12 else "?", spec, .Upper)
	case 'B':      return true, put_text(out, TIME_MONTHS[c.mon] if 0 <= c.mon && c.mon < 12 else "?", spec, .Upper)
	case 'c':      return true, put_composite(out, "%a %b %e %H:%M:%S %Y", spec, lay)
	case 'C':      return true, put_number(out, 2, c.year / 100 - i64(c.year % 100 < 0), spec, '0')
	case 'd':      return true, put_number(out, 2, c.mday, spec, '0')
	case 'D':      return true, put_composite(out, "%m/%d/%y", spec, lay)
	case 'e':      return true, put_number(out, 2, c.mday, spec, '_')
	case 'F':      return true, put_composite(out, "%Y-%m-%d", spec, lay)
	case 'g':      y, _ := iso_week(c); return true, put_number(out, 2, (y % 100 + 100) % 100, spec, '0')
	case 'G':      y, _ := iso_week(c); return true, put_number(out, 4, y, spec, '0')
	case 'H':      return true, put_number(out, 2, c.hour, spec, '0')
	case 'I':      return true, put_number(out, 2, hour12, spec, '0')
	case 'j':      return true, put_number(out, 3, c.yday + 1, spec, '0')
	case 'k':      return true, put_number(out, 2, c.hour, spec, '_')
	case 'l':      return true, put_number(out, 2, hour12, spec, '_')
	case 'm':      return true, put_number(out, 2, c.mon + 1, spec, '0')
	case 'M':      return true, put_number(out, 2, c.min, spec, '0')
	case 'n':      return true, put_text(out, "\n", spec)
	case 'p':      return true, put_text(out, "PM" if c.hour >= 12 else "AM", spec, .Lower)
	case 'P':      return true, put_text(out, "pm" if c.hour >= 12 else "am", spec)
	case 'r':      return true, put_composite(out, "%I:%M:%S %p", spec, lay)
	case 'R':      return true, put_composite(out, "%H:%M", spec, lay)
	case 's':      return true, put_number(out, 1, lay.secs, spec, '0')
	case 'S':      return true, put_number(out, 2, c.sec, spec, '0')
	case 't':      return true, put_text(out, "\t", spec)
	case 'T', 'X': return true, put_composite(out, "%H:%M:%S", spec, lay)
	case 'u':      return true, put_number(out, 1, c.wday if c.wday != 0 else 7, spec, '0')
	case 'U':      return true, put_number(out, 2, (c.yday - c.wday + 7) / 7, spec, '0')
	case 'V':      _, week := iso_week(c); return true, put_number(out, 2, week, spec, '0')
	case 'w':      return true, put_number(out, 1, c.wday, spec, '0')
	case 'W':      return true, put_number(out, 2, (c.yday - (c.wday - 1 + 7) % 7 + 7) / 7, spec, '0')
	case 'x':      return true, put_composite(out, "%m/%d/%y", spec, lay)
	case 'y':      return true, put_number(out, 2, (c.year % 100 + 100) % 100, spec, '0')
	case 'Y':      return true, put_number(out, 4, c.year, spec, '0')
	case 'z':
		off := lay.zone.offset
		if !put_text(out, "-" if off < 0 else "+", {}) {
			return true, false
		}
		return true, put_number(out, 4, abs(off) / 3600 * 100 + abs(off) % 3600 / 60, Spec{pad = spec.pad, width = max(spec.width - 1, 0)}, '0')
	case 'Z':      return true, put_text(out, lay.zone.name, spec, .Lower)
	case:          return false, true
	}
}

@(private = "file")
put_composite :: proc(out: ^[dynamic]u8, format: string, spec: Spec, lay: ^Layout) -> bool {
	inner := make([dynamic]u8, out.allocator)
	defer delete(inner)
	if !write_conversions(&inner, format, lay) {
		return false
	}
	return put_text(out, string(inner[:]), spec)
}

@(private = "file")
put_text :: proc(out: ^[dynamic]u8, s: string, spec: Spec, flip := Flip.None) -> bool {
	if spec.pad != '-' && spec.width > len(s) {
		for _ in len(s) ..< spec.width {
			if _, err := append(out, '0' if spec.pad == '0' else ' '); err != nil {
				return false
			}
		}
	}
	up, down := spec.upper || (spec.flip && flip == .Upper), spec.flip && flip == .Lower
	for b in transmute([]u8)s {
		if _, err := append(out, (b - 32) if (up && 'a' <= b && b <= 'z') else ((b + 32) if (down && 'A' <= b && b <= 'Z') else b)); err != nil {
			return false
		}
	}
	return true
}

@(private = "file")
put_number :: proc(out: ^[dynamic]u8, digits: int, n: i64, spec: Spec, fill: u8) -> bool {
	buf: [24]u8
	text := strconv.write_uint(buf[:], u64(abs(n)), 10)
	pad := spec.pad if spec.pad != 0 else fill
	total := max(digits, spec.width) if pad != '-' else 0
	zeros := pad != '_' && pad != '-'
	room := total - len(text) - int(n < 0)
	if zeros && n < 0 {
		if _, err := append(out, '-'); err != nil {
			return false
		}
	}
	for _ in 0 ..< max(room, 0) {
		if _, err := append(out, '0' if zeros else ' '); err != nil {
			return false
		}
	}
	if !zeros && n < 0 {
		if _, err := append(out, '-'); err != nil {
			return false
		}
	}
	_, err := append(out, text)
	return err == nil
}

@(private = "file")
iso_week :: proc(c: Civil) -> (year, week: i64) {
	weeks_days :: proc(yday, wday: i64) -> i64 { return yday - (yday - wday + 4 + 378) % 7 + 3 }
	year = c.year
	days := weeks_days(c.yday, c.wday)
	if days < 0 {
		year -= 1
		days = weeks_days(c.yday + 365 + i64(spell.is_leap_year(year)), c.wday)
	} else if d := weeks_days(c.yday - (365 + i64(spell.is_leap_year(year))), c.wday); d >= 0 {
		year += 1
		days = d
	}
	return year, days / 7 + 1
}
