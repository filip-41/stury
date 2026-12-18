package jq

import "stury:lib/query"

// jq's time builtins: gmtime, localtime, mktime, strftime, strflocaltime, strptime, and stury's fromrfc3339 and
// torfc3339, each over the engine's calendar. The local zone is the hooks'.

@(private)
zones_of :: proc(m: ^Machine) -> Zones {
	if m.hooks != nil && m.hooks.zone != nil {
		return {data = m.hooks.data, at = m.hooks.zone}
	}
	return {}
}

@(private)
v_time :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	switch b.name {
	case "gmtime":
		res, status = break_time(h, x, {}, false)
	case "localtime":
		res, status = break_time(h, x, zones_of(m), true)
	case "mktime":
		res, status = make_time(h, x)
		if status == .Ok {
			// jq's mktime calls timegm on a C `struct tm` and refuses instants before 1900-01-01T00:00:00Z.
			if query.as_f64(res) < -2208988800 {
				query.release(h, res)
				return query.NULL, raise_text(m, "invalid gmtime representation")
			}
		}
	case "strftime":
		// Use UTC zone (local = true with empty Zones -> "UTC") matching macOS jq 1.8.2
		// (glibc's C-locale `gmtime` renders "GMT"; broken-down arrays that fail UTC zone resolution fall back to local = false).
		res, status = format_time(h, x, args[0], {}, true)
		if status == .Error && h.err.op == .Time && Time_Fault(h.err.sub) == .Datetime && query.type_of(x) == .Array {
			query.clear_error(h)
			res, status = format_time(h, x, args[0], {}, false)
		}
	case "strflocaltime":
		res, status = format_time(h, x, args[0], zones_of(m), true)
	case "strptime":
		res, status = parse_time(h, x, args[0], zones_of(m))
		if status == .Ok && res.kind == .Array {
			items := query.items_of(res)
			// When no date field was parsed, `parse_time` leaves sentinel wday=8, yday=367; match jq 1.8.2's [..., 6, -1].
			if len(items) >= 8 && items[6].kind == .Int && items[6].i == 8 && items[7].kind == .Int && items[7].i == 367 {
				items[6] = query.int_value(6)
				items[7] = query.int_value(-1)
			}
		}
	case "date":
		arg := args[0] if len(args) > 0 else x
		res, status = query.date_literal_value(h, arg)
	case "fromrfc3339":
		res, status = query.from_rfc3339(h, x)
	case:
		res, status = query.to_rfc3339(h, x)
	}
	if status == .Error && h.err.op == .Time {
		return query.NULL, raise_time_error(m, b)
	}
	return res, status
}

// The engine's time error in the heap, raised as `b`'s message.
@(private)
raise_time_error :: proc(m: ^Machine, b: ^Builtin) -> query.Status {
	e := query.take_error(m.h)
	defer query.destroy_error(m.h, &e)
	out := make([dynamic]u8, m.h.allocator)
	defer delete(out)
	write_time_error(&out, b.name, &e)
	return raise_owned_text(m, string(out[:]))
}
