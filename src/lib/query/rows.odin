package query

// Reshaping arrays of records: `melt` (wide -> long) and `pivot` (long -> wide).

@(require_results)
melt :: proc(h: ^Heap, v, ids, var, val: Value) -> (res: Value, status: Status) {
	xs := reshaped(h, v, ids, var, val) or_return
	defer release(h, xs)
	id_set: Value_Set
	build_id_set(&id_set, h, ids) or_return
	defer value_set_destroy(&id_set)
	out := make_array(h, len(items_of(xs))) or_return
	defer if status != .Ok { release(h, out) }
	for r in items_of(xs) {
		melt_row(h, r, &id_set, var, val, &out) or_return
	}
	return out, .Ok
}

@(private = "file")
melt_row :: proc(h: ^Heap, r: Value, id_set: ^Value_Set, var, val: Value, out: ^Value) -> Status {
	row := built(h, r) or_return
	defer release(h, row)
	id := id_of_built(h, row, id_set) or_return
	defer release(h, id)
	for e in entries_of(row) {
		_, found, fst := value_set_find(id_set, e.key)
		if fst != .Ok { return fst }
		if found { continue }
		long := retain(id)
		s := object_put(h, &long, retain(var), retain(e.key))
		if s == .Ok { s = object_put(h, &long, retain(val), retain(e.value)) }
		if s == .Ok { s = append_owned(h, out, long) } else { release(h, long) }
		if s != .Ok { return s }
	}
	return .Ok
}

@(require_results)
pivot :: proc(h: ^Heap, v, ids, var, val: Value, coll := JSON_ORDER) -> (res: Value, status: Status) {
	xs := reshaped(h, v, ids, var, val) or_return
	defer release(h, xs)
	id_set: Value_Set
	build_id_set(&id_set, h, ids) or_return
	defer value_set_destroy(&id_set)
	rows := items_of(xs)
	keys := make_array(h, len(rows)) or_return
	defer release(h, keys)
	names := make_array(h, len(rows)) or_return
	defer release(h, names)
	for r in rows {
		append_owned(h, &keys, id_of(h, r, &id_set) or_return) or_return
		append_owned(h, &names, member_or_null(h, r, var) or_return) or_return
	}
	cols := runs_by(h, names, ABSENT, .First, coll) or_return
	defer release(h, cols)
	col_items := items_of(cols)
	for c in col_items {
		if type_of(c) != .String {
			return NULL, fail(h, .Types, .Index, cols, c, detail = "object key")
		}
	}
	groups := runs_by(h, xs, keys, .Group, coll) or_return
	defer release(h, groups)
	out := make_array(h, len(items_of(groups))) or_return
	defer if status != .Ok { release(h, out) }
	for g in items_of(groups) {
		append_owned(h, &out, pivot_group(h, items_of(g), &id_set, var, val, col_items) or_return) or_return
	}
	return out, .Ok
}

@(private = "file")
pivot_group :: proc(h: ^Heap, rows: []Value, id_set: ^Value_Set, var, val: Value, cols: []Value) -> (res: Value, status: Status) {
	wide := id_of(h, rows[0], id_set) or_return
	defer if status != .Ok { release(h, wide) }
	for c in cols {
		object_put(h, &wide, retain(c), NULL) or_return
	}
	for r in rows {
		name := member_or_null(h, r, var) or_return
		if type_of(name) != .String {
			release(h, name)
			continue
		}
		x, xs := member_or_null(h, r, val)
		if xs != .Ok {
			release(h, name)
			return NULL, xs
		}
		object_put(h, &wide, name, x) or_return
	}
	return wide, .Ok
}

@(private = "file")
reshaped :: proc(h: ^Heap, v, ids, var, val: Value) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	if type_of(ids) != .Array || type_of(var) != .String || type_of(val) != .String {
		return NULL, fail(h, .Types, .Reshape, ids)
	}
	xs := built(h, v) or_return
	for r in items_of(xs) {
		if type_of(r) != .Object {
			s := fail(h, .Types, .Keys, r)
			release(h, xs)
			return NULL, s
		}
	}
	return xs, .Ok
}

@(private = "file")
build_id_set :: proc(vs: ^Value_Set, h: ^Heap, ids: Value) -> (status: Status) {
	value_set_init(vs, h, Key_Mode{.Distinct_Absent})
	defer if status != .Ok { value_set_destroy(vs) }
	c := cursor_open(h, ids) or_return
	defer cursor_close(&c)
	for {
		_, id, more := cursor_next(h, &c) or_return
		if !more {
			return .Ok
		}
		_, _, ast := value_set_add(vs, id)
		release(h, id)
		if ast != .Ok {
			return ast
		}
	}
}

@(private = "file")
id_of :: proc(h: ^Heap, r: Value, id_set: ^Value_Set) -> (res: Value, status: Status) {
	row := built(h, r) or_return
	defer release(h, row)
	return id_of_built(h, row, id_set)
}

@(private = "file")
id_of_built :: proc(h: ^Heap, row: Value, id_set: ^Value_Set) -> (res: Value, status: Status) {
	id := make_object(h, 0) or_return
	defer if status != .Ok { release(h, id) }
	for e in entries_of(row) {
		_, found, fst := value_set_find(id_set, e.key)
		if fst != .Ok { return NULL, fst }
		if found {
			object_put(h, &id, retain(e.key), retain(e.value)) or_return
		}
	}
	return id, .Ok
}

@(private = "file")
member_or_null :: proc(h: ^Heap, r, key: Value) -> (res: Value, status: Status) {
	x := member(h, r, text_of(key)) or_return
	return NULL if x.kind == .Absent else x, .Ok
}
