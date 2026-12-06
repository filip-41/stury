package jq

import "stury:lib/query"

// Reshaping arrays of records: fill_forward, melt (wide -> long), and pivot (long -> wide).

@(private, require_results)
fill_forward :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	if query.type_of(v) != .Array {
		return query.NULL, query.fail(h, .Types, .Iterate, v)
	}
	xs := query.built(h, v) or_return
	defer query.release(h, xs)
	seen := query.make_object(h, 0) or_return
	defer query.release(h, seen)
	last := query.NULL
	defer query.release(h, last)
	out := query.make_array(h, len(query.items_of(xs))) or_return
	defer if status != .Ok { query.release(h, out) }
	for x in query.items_of(xs) {
		query.append_owned(h, &out, fill_one(h, x, &last, &seen) or_return) or_return
	}
	return out, .Ok
}

@(private = "file")
fill_one :: proc(h: ^query.Heap, x: query.Value, last, seen: ^query.Value) -> (res: query.Value, status: query.Status) {
	#partial switch query.type_of(x) {
	case .Null:   return query.retain(last^), .Ok
	case .Object:
	case:
		query.release(h, last^)
		last^ = query.retain(x)
		return query.retain(x), .Ok
	}
	row := query.built(h, x) or_return
	defer if status != .Ok { query.release(h, row) }
	for e in query.entries_of(row) {
		if query.type_of(e.value) != .Null {
			query.object_put(h, seen, query.retain(e.key), query.retain(e.value)) or_return
		}
	}
	for e in query.entries_of(row) {
		if query.type_of(e.value) == .Null {
			if before := query.member(h, seen^, query.text_of(e.key)) or_return; before.kind != .Absent {
				query.object_put(h, &row, query.retain(e.key), before) or_return
			}
		}
	}
	return row, .Ok
}

@(private, require_results)
melt :: proc(h: ^query.Heap, v, ids, var, val: query.Value) -> (res: query.Value, status: query.Status) {
	xs := reshaped(h, v, ids, var, val) or_return
	defer query.release(h, xs)
	out := query.make_array(h, len(query.items_of(xs))) or_return
	defer if status != .Ok { query.release(h, out) }
	for r in query.items_of(xs) {
		melt_row(h, r, ids, var, val, &out) or_return
	}
	return out, .Ok
}

@(private = "file")
melt_row :: proc(h: ^query.Heap, r, ids, var, val: query.Value, out: ^query.Value) -> query.Status {
	row := query.built(h, r) or_return
	defer query.release(h, row)
	id := id_of(h, row, ids) or_return
	defer query.release(h, id)
	for e in query.entries_of(row) {
		if in_ids(h, e.key, ids) or_return {
			continue
		}
		long := query.retain(id)
		s := query.object_put(h, &long, query.retain(var), query.retain(e.key))
		if s == .Ok { s = query.object_put(h, &long, query.retain(val), query.retain(e.value)) }
		if s == .Ok { s = query.append_owned(h, out, long) } else { query.release(h, long) }
		if s != .Ok { return s }
	}
	return .Ok
}

@(require_results)
pivot :: proc(h: ^query.Heap, v, ids, var, val: query.Value, coll := query.JSON_ORDER) -> (res: query.Value, status: query.Status) {
	xs := reshaped(h, v, ids, var, val) or_return
	defer query.release(h, xs)
	rows := query.items_of(xs)
	keys := query.make_array(h, len(rows)) or_return
	defer query.release(h, keys)
	names := query.make_array(h, len(rows)) or_return
	defer query.release(h, names)
	for r in rows {
		query.append_owned(h, &keys, id_of(h, r, ids) or_return) or_return
		query.append_owned(h, &names, member_or_null(h, r, var) or_return) or_return
	}
	cols := query.runs_by(h, names, query.ABSENT, .First, coll) or_return
	defer query.release(h, cols)
	groups := query.runs_by(h, xs, keys, .Group, coll) or_return
	defer query.release(h, groups)
	out := query.make_array(h, len(query.items_of(groups))) or_return
	defer if status != .Ok { query.release(h, out) }
	for g in query.items_of(groups) {
		query.append_owned(h, &out, pivot_group(h, query.items_of(g), ids, var, val, query.items_of(cols)) or_return) or_return
	}
	return out, .Ok
}

@(private = "file")
pivot_group :: proc(h: ^query.Heap, rows: []query.Value, ids, var, val: query.Value, cols: []query.Value) -> (res: query.Value, status: query.Status) {
	wide := id_of(h, rows[0], ids) or_return
	defer if status != .Ok { query.release(h, wide) }
	for c in cols {
		if query.type_of(c) != .String {
			return query.NULL, query.fail(h, .Types, .Index, wide, c, detail = "object key")
		}
		x := query.NULL
		#reverse for r in rows {
			name := member_or_null(h, r, var) or_return
			same, s := query.equal(h, name, c)
			query.release(h, name)
			if s == .Ok && same { x, s = member_or_null(h, r, val) }
			if s != .Ok { return query.NULL, s }
			if same { break }
		}
		query.object_put(h, &wide, query.retain(c), x) or_return
	}
	return wide, .Ok
}

@(private = "file")
reshaped :: proc(h: ^query.Heap, v, ids, var, val: query.Value) -> (res: query.Value, status: query.Status) {
	if query.type_of(v) != .Array {
		return query.NULL, query.fail(h, .Types, .Iterate, v)
	}
	if query.type_of(ids) != .Array || query.type_of(var) != .String || query.type_of(val) != .String {
		return query.NULL, query.fail(h, .Types, .Reshape, ids)
	}
	xs := query.built(h, v) or_return
	for r in query.items_of(xs) {
		if query.type_of(r) != .Object {
			query.release(h, xs)
			return query.NULL, query.fail(h, .Types, .Keys, r)
		}
	}
	return xs, .Ok
}

@(private = "file")
id_of :: proc(h: ^query.Heap, r, ids: query.Value) -> (res: query.Value, status: query.Status) {
	row := query.built(h, r) or_return
	defer query.release(h, row)
	id := query.make_object(h, 0) or_return
	defer if status != .Ok { query.release(h, id) }
	for e in query.entries_of(row) {
		if in_ids(h, e.key, ids) or_return {
			query.object_put(h, &id, query.retain(e.key), query.retain(e.value)) or_return
		}
	}
	return id, .Ok
}

@(private = "file")
in_ids :: proc(h: ^query.Heap, key, ids: query.Value) -> (res: bool, status: query.Status) {
	c := query.cursor_open(h, ids) or_return
	defer query.cursor_close(&c)
	for {
		_, id, more := query.cursor_next(h, &c) or_return
		if !more {
			return false, .Ok
		}
		same, s := query.equal(h, key, id)
		query.release(h, id)
		if s != .Ok || same {
			return same, s
		}
	}
}

@(private = "file")
member_or_null :: proc(h: ^query.Heap, r, key: query.Value) -> (res: query.Value, status: query.Status) {
	x := query.member(h, r, query.text_of(key)) or_return
	return query.NULL if x.kind == .Absent else x, .Ok
}
