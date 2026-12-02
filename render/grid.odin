package render

import "base:runtime"
import "core:strconv"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Tabular extraction from one `tape.Document` or a document batch into a `Render_Grid`.

// Distinct-key count past which `Grid_Builder` allocates an open-addressing lookup table (`key_slots`).
@(private = "file")
KEY_HASH_THRESHOLD :: 8
#assert(KEY_HASH_THRESHOLD * 2 < 32)

@(private)
Grid_Builder :: struct {
	grid:      ^Render_Grid,
	mode:      Mode,
	opts:      Options,
	scratch:   [dynamic]u8,
	key_buf:   [dynamic]u8,
	keys:      [dynamic]Key_Span,
	key_slots: []u32, // 1-based index into `keys` (0 = empty), power-of-2 length when allocated
	row_vals:  []tape.Node_Index,
	alloc:     runtime.Allocator,
}

@(private = "file")
grid_builder_init :: proc(b: ^Grid_Builder, grid: ^Render_Grid, mode: Mode, opts: Options, allocator: runtime.Allocator) {
	grid^ = {}
	grid.text_buf.allocator, grid.headers.allocator, grid.cells.allocator = allocator, allocator, allocator
	b^ = {grid = grid, mode = mode, opts = opts, alloc = allocator}
	b.scratch.allocator, b.key_buf.allocator, b.keys.allocator = allocator, allocator, allocator
}

@(private = "file")
grid_builder_drop :: proc(b: ^Grid_Builder) {
	delete(b.scratch)
	delete(b.key_buf)
	delete(b.keys)
	if len(b.key_slots) > 0 {
		runtime.mem_free_with_size(raw_data(b.key_slots), len(b.key_slots) * size_of(u32), b.alloc)
	}
	if len(b.row_vals) > 0 {
		runtime.mem_free_with_size(raw_data(b.row_vals), len(b.row_vals) * size_of(tape.Node_Index), b.alloc)
	}
}

@(private = "file", require_results)
reserve_grid_cells :: proc(b: ^Grid_Builder, rows, cols: int) -> runtime.Allocator_Error {
	if rows <= 0 || cols <= 0 || rows > max(int) / cols {
		return nil
	}
	return reserve(&b.grid.cells, rows * cols)
}

@(private = "file", require_results)
classify_row_node :: proc(doc: ^tape.Document, at: tape.Node_Index, all_objects, all_arrays: ^bool, max_arr_len: ^int) -> write.Error {
	n := doc.nodes[at]
	if n.kind >= .Array && n.spelling & tape.CONTAINER_PARTIAL != 0 {
		return write.Refused{at, .Partial}
	}
	if n.kind != .Object {
		all_objects^ = false
	}
	if n.kind != .Array {
		all_arrays^ = false
	} else {
		max_arr_len^ = max(max_arr_len^, tape.child_count(doc, at, n))
	}
	return nil
}

@(private = "file", require_results)
finalize_key_headers :: proc(b: ^Grid_Builder) -> (has_keys: bool, err: write.Error) {
	if len(b.keys) == 0 {
		return false, nil
	}
	if b.opts.sort_keys {
		sort_spans(b.keys[:], b.key_buf[:], b.alloc) or_return
		if len(b.key_slots) > 0 {
			key_slots_fill(b.key_slots, b.keys[:], b.key_buf[:])
		}
	}
	reserve(&b.grid.headers, len(b.keys)) or_return
	for ks in b.keys {
		append_escaped_span(b, &b.grid.headers, string(b.key_buf[ks.lo:][:ks.n])) or_return
	}
	if len(b.keys) > max(int) / size_of(tape.Node_Index) {
		return false, .Out_Of_Memory
	}
	raw := tape.alloc_exact(len(b.keys) * size_of(tape.Node_Index), align_of(tape.Node_Index), b.alloc) or_return
	b.row_vals = ([^]tape.Node_Index)(raw_data(raw))[:len(b.keys)]
	return true, nil
}

@(private, require_results)
grid_build_doc :: proc(grid: ^Render_Grid, doc: ^tape.Document, mode: Mode, opts: Options, allocator: runtime.Allocator) -> write.Error {
	b: Grid_Builder
	grid_builder_init(&b, grid, mode, opts, allocator)
	defer grid_builder_drop(&b)

	w: write.Tree
	write.tree_start(&w, doc, {node = opts.node}, {}, allocator) or_return
	defer write.tree_end(&w)

	root := opts.node
	node := doc.nodes[root]
	if node.kind >= .Array && node.spelling & tape.CONTAINER_PARTIAL != 0 {
		return write.Refused{root, .Partial}
	}
	switch node.kind {
	case .Array:
		if keys, is_table := tape.table_keys(doc, root); is_table && len(keys) > 0 {
			return build_delimited_table(&b, &w, root, keys)
		}
		return build_array(&b, &w, root)
	case .Object:
		return build_single_object(&b, &w, root)
	case .Null, .False, .True, .Number, .Bytes, .String, .Plain, .End:
		append_raw_span(&b, &b.grid.headers, "value") or_return
		append_value_cell(&b, &w, root) or_return
		b.grid.rows = 1
	}
	return nil
}

@(private = "file")
Row_Pass :: enum u8 { Collect_Keys, Object_Row, Array_Row, Value_Cell }

@(private = "file", require_results)
build_rows :: proc(
	b: ^Grid_Builder,
	docs: []tape.Document,
	w: ^write.Tree,
	root, end: tape.Node_Index,
	row_count: int,
	all_objects, all_arrays: bool,
	max_arr_len: int,
) -> write.Error {
	run_one :: proc(b: ^Grid_Builder, w: ^write.Tree, at: tape.Node_Index, pass: Row_Pass, max_arr_len: int) -> write.Error {
		switch pass {
		case .Collect_Keys: return scan_object_members(b, w, at, true)
		case .Object_Row:   return append_object_row(b, w, at)
		case .Array_Row:    return append_array_row(b, w, at, max_arr_len)
		case .Value_Cell:
			append_value_cell(b, w, at) or_return
			b.grid.rows += 1
		}
		return nil
	}
	run_all :: proc(b: ^Grid_Builder, docs: []tape.Document, w: ^write.Tree, root, end: tape.Node_Index, pass: Row_Pass, max_arr_len: int) -> write.Error {
		if len(docs) == 0 {
			for at := root + 1; at < end; at = tape.node_after(w.doc, at) {
				run_one(b, w, at, pass, max_arr_len) or_return
			}
			return nil
		}
		for &d in docs {
			w.doc = &d
			w.nodes = raw_data(d.nodes)
			w.reader = {&d, nil}
			w.err = nil
			run_one(b, w, b.opts.node, pass, max_arr_len) or_return
		}
		return nil
	}

	if all_objects {
		run_all(b, docs, w, root, end, .Collect_Keys, 0) or_return
		if !(finalize_key_headers(b) or_return) {
			return nil
		}
		reserve_grid_cells(b, row_count, len(b.keys)) or_return
		return run_all(b, docs, w, root, end, .Object_Row, 0)
	}
	if all_arrays {
		if max_arr_len == 0 {
			return nil
		}
		add_index_headers(b, max_arr_len) or_return
		reserve_grid_cells(b, row_count, max_arr_len) or_return
		return run_all(b, docs, w, root, end, .Array_Row, max_arr_len)
	}
	append_raw_span(b, &b.grid.headers, "value") or_return
	reserve_grid_cells(b, row_count, 1) or_return
	return run_all(b, docs, w, root, end, .Value_Cell, 0)
}

@(private, require_results)
grid_build_docs :: proc(grid: ^Render_Grid, docs: []tape.Document, mode: Mode, opts: Options, allocator: runtime.Allocator) -> write.Error {
	b: Grid_Builder
	grid_builder_init(&b, grid, mode, opts, allocator)
	defer grid_builder_drop(&b)
	if len(docs) == 0 {
		return nil
	}
	all_objects, all_arrays := true, true
	max_arr_len := 0
	for &d in docs {
		write.tree_check_root(&d, opts.node) or_return
		classify_row_node(&d, opts.node, &all_objects, &all_arrays, &max_arr_len) or_return
	}
	tw: write.Tree
	write.tree_start(&tw, &docs[0], {node = opts.node}, {}, allocator) or_return
	defer write.tree_end(&tw)
	return build_rows(&b, docs, &tw, 0, 0, len(docs), all_objects, all_arrays, max_arr_len)
}

@(private = "file", require_results)
build_delimited_table :: proc(b: ^Grid_Builder, w: ^write.Tree, root: tape.Node_Index, keys: []tape.Node) -> write.Error {
	doc := w.doc
	Col_Order :: struct { span: Key_Span, col: int }
	ordered := make([dynamic]Col_Order, b.alloc)
	defer delete(ordered)
	reserve(&ordered, len(keys)) or_return

	for j in 0 ..< len(keys) {
		if tape.column_dropped(doc, keys, j, len(keys)) {
			continue
		}
		s, ok := write.text_of_token(w, keys[j])
		if !ok {
			return no_text_err(w, root)
		}
		lo := len(b.key_buf)
		buf_put(&b.key_buf, s) or_return
		append(&ordered, Col_Order{span = {lo = lo, n = len(s)}, col = j}) or_return
	}
	if len(ordered) == 0 {
		return nil
	}
	if b.opts.sort_keys {
		sort_spans(ordered[:], b.key_buf[:], b.alloc) or_return
	}
	reserve(&b.grid.headers, len(ordered)) or_return
	for item in ordered {
		append_escaped_span(b, &b.grid.headers, string(b.key_buf[item.span.lo:][:item.span.n])) or_return
	}

	reserve_grid_cells(b, tape.child_count(doc, root, doc.nodes[root]), len(ordered)) or_return
	dups_last := tape.tabular_dups_last(doc, len(ordered), len(keys))
	end := tape.node_after(doc, root)
	for at := root + 1; at < end; at = tape.node_after(doc, at) {
		row := doc.nodes[at]
		if row.kind >= .Array && row.spelling & tape.CONTAINER_PARTIAL != 0 {
			return write.Refused{at, .Partial}
		}
		cell_count := int(row.n) - 1
		for item in ordered {
			if item.col < cell_count {
				append_value_cell(b, w, at + 1 + tape.Node_Index(item.col)) or_return
			} else if dups_last {
				// Under `.Last`, a short ragged row resolves a duplicate header to its rightmost present column.
				name := string(b.key_buf[item.span.lo:][:item.span.n])
				if val, p := tape.member(w.reader, at, name); p == .Found {
					append_value_cell(b, w, val) or_return
				} else {
					append_absent_cell(b) or_return
				}
			} else {
				append_absent_cell(b) or_return
			}
		}
		b.grid.rows += 1
	}
	return nil
}

@(private = "file", require_results)
build_array :: proc(b: ^Grid_Builder, w: ^write.Tree, root: tape.Node_Index) -> write.Error {
	doc := w.doc
	end := tape.node_after(doc, root)
	if root + 1 >= end {
		return nil
	}
	all_objects, all_arrays := true, true
	max_arr_len, row_count := 0, 0
	for at := root + 1; at < end; at = tape.node_after(doc, at) {
		classify_row_node(doc, at, &all_objects, &all_arrays, &max_arr_len) or_return
		row_count += 1
	}
	return build_rows(b, nil, w, root, end, row_count, all_objects, all_arrays, max_arr_len)
}

@(private = "file", require_results)
build_single_object :: proc(b: ^Grid_Builder, w: ^write.Tree, root: tape.Node_Index) -> write.Error {
	if root + 1 >= tape.node_after(w.doc, root) {
		return nil
	}
	Member_Entry :: struct { span: Key_Span, val_node: tape.Node_Index }
	members := make([dynamic]Member_Entry, b.alloc)
	defer delete(members)
	if n_est := tape.child_count(w.doc, root, w.doc.nodes[root]); n_est > 0 {
		reserve(&members, n_est) or_return
	}

	oc := object_open(w, root, b.alloc) or_return
	defer object_close(&oc)
	for {
		raw, val, more := object_next(b, w, &oc) or_return
		if !more {
			break
		}
		lo := len(b.key_buf)
		buf_bytes(&b.key_buf, raw) or_return
		append(&members, Member_Entry{span = {lo = lo, n = len(raw)}, val_node = val}) or_return
	}
	if len(members) == 0 {
		return nil
	}
	if b.opts.sort_keys {
		sort_spans(members[:], b.key_buf[:], b.alloc) or_return
	}
	append_raw_span(b, &b.grid.headers, "key") or_return
	append_raw_span(b, &b.grid.headers, "value") or_return
	reserve_grid_cells(b, len(members), 2) or_return
	for m in members {
		append_escaped_span(b, &b.grid.cells, string(b.key_buf[m.span.lo:][:m.span.n])) or_return
		append_value_cell(b, w, m.val_node) or_return
		b.grid.rows += 1
	}
	return nil
}

@(private = "file")
Object_Cursor :: struct {
	c:       tape.Children,
	root, k: tape.Node_Index,
	end:     tape.Node_Index,
	dsv:     bool,
}

@(private = "file", require_results)
object_open :: proc(w: ^write.Tree, obj_at: tape.Node_Index, allocator: runtime.Allocator) -> (oc: Object_Cursor, err: write.Error) {
	doc := w.doc
	end := tape.node_after(doc, obj_at)
	oc = {root = obj_at, k = obj_at + 1, end = end}
	if obj_at + 1 >= end {
		return oc, nil
	}
	// DSV row `.Object` nodes store value cells with no key nodes; read keys via `tape.children` / `cell_key`.
	// Regular objects walk `node_after` directly to preserve repeated tags and multi-node container keys.
	if write.tree_tables(w) && doc.nodes[obj_at + 1].role != .Key {
		c, cp := tape.children(w.reader, obj_at, allocator) or_return
		if cp == .Not_Loaded {
			tape.destroy_children(&c)
			return {}, write.Refused{obj_at, .Partial}
		}
		if cp == .Found && c.keys_n != 0 {
			oc.c, oc.dsv = c, true
			return oc, nil
		}
		tape.destroy_children(&c)
	}
	return oc, nil
}

@(private = "file")
object_close :: #force_inline proc(oc: ^Object_Cursor) {
	if oc.dsv {
		tape.destroy_children(&oc.c)
	}
}

@(private = "file", require_results)
object_next :: #force_inline proc(b: ^Grid_Builder, w: ^write.Tree, oc: ^Object_Cursor) -> (raw: []u8, val: tape.Node_Index, more: bool, err: write.Error) {
	if oc.dsv {
		_, val_node, p := tape.next_child(w.reader, &oc.c, .Default)
		if p != .Found {
			return nil, tape.NO_NODE, false, nil
		}
		ks, ok := write.text_of_token(w, tape.cell_key(w.reader, oc.c))
		if !ok {
			return nil, tape.NO_NODE, false, no_text_err(w, oc.root)
		}
		return transmute([]u8)ks, val_node, true, nil
	}
	if oc.k >= oc.end {
		return nil, tape.NO_NODE, false, nil
	}
	doc := w.doc
	k := oc.k
	val = tape.node_after(doc, k)
	oc.k = tape.node_after(doc, val)
	if kind := doc.nodes[k].kind; kind == .String || kind == .Plain {
		s, ok := write.text_of(w, k)
		if !ok {
			return nil, tape.NO_NODE, false, no_text_err(w, k)
		}
		return transmute([]u8)s, val, true, nil
	}
	clear(&b.scratch)
	format_key_raw(b, w, k) or_return
	return b.scratch[:], val, true, nil
}

@(private = "file", require_results)
hash_bytes :: #force_inline proc "contextless" (b: []u8) -> u32 {
	h := u32(2166136261)
	for c in b {
		h = (h ~ u32(c)) * 16777619
	}
	return h
}

@(private = "file")
key_slots_insert :: #force_inline proc "contextless" (slots: []u32, raw: []u8, idx: int) {
	mask := u32(len(slots) - 1)
	i := hash_bytes(raw) & mask
	for slots[i] != 0 {
		i = (i + 1) & mask
	}
	slots[i] = u32(idx + 1)
}

@(private = "file")
key_slots_fill :: proc "contextless" (slots: []u32, keys: []Key_Span, key_buf: []u8) {
	runtime.mem_zero(raw_data(slots), len(slots) * size_of(u32))
	for ks, idx in keys {
		key_slots_insert(slots, key_buf[ks.lo:][:ks.n], idx)
	}
}

@(private = "file", require_results)
key_slots_grow :: proc(b: ^Grid_Builder) -> runtime.Allocator_Error {
	if len(b.key_slots) > max(int) / (2 * size_of(u32)) {
		return .Out_Of_Memory
	}
	size := max(32, len(b.key_slots) * 2)
	raw := tape.alloc_exact(size * size_of(u32), align_of(u32), b.alloc) or_return
	slots := ([^]u32)(raw_data(raw))[:size]
	key_slots_fill(slots, b.keys[:], b.key_buf[:])
	if len(b.key_slots) > 0 {
		runtime.mem_free_with_size(raw_data(b.key_slots), len(b.key_slots) * size_of(u32), b.alloc)
	}
	b.key_slots = slots
	return nil
}

@(private = "file", require_results)
find_key_col :: #force_inline proc "contextless" (b: ^Grid_Builder, raw: []u8, hint: int) -> (int, bool) {
	raw_s := string(raw)
	if hint >= 0 && hint < len(b.keys) {
		if hs := b.keys[hint]; string(b.key_buf[hs.lo:][:hs.n]) == raw_s {
			return hint, true
		}
	}
	if len(b.key_slots) == 0 {
		for ks, idx in b.keys {
			if string(b.key_buf[ks.lo:][:ks.n]) == raw_s {
				return idx, true
			}
		}
		return -1, false
	}
	mask := u32(len(b.key_slots) - 1)
	for i := hash_bytes(raw) & mask; ; i = (i + 1) & mask {
		slot := b.key_slots[i]
		if slot == 0 {
			return -1, false
		}
		idx := int(slot - 1)
		if ks := b.keys[idx]; string(b.key_buf[ks.lo:][:ks.n]) == raw_s {
			return idx, true
		}
	}
}

@(private = "file", require_results)
record_distinct_key :: proc(b: ^Grid_Builder, raw: []u8, hint: int) -> runtime.Allocator_Error {
	if _, found := find_key_col(b, raw, hint); found {
		return nil
	}
	when size_of(int) > size_of(u32) {
		if len(b.keys) >= int(max(u32) - 1) {
			return .Out_Of_Memory
		}
	}
	if len(b.keys) >= KEY_HASH_THRESHOLD && (len(b.key_slots) == 0 || (len(b.keys) + 1) * 2 > len(b.key_slots)) {
		key_slots_grow(b) or_return
	}
	idx, lo := len(b.keys), len(b.key_buf)
	append(&b.key_buf, ..raw) or_return
	append(&b.keys, Key_Span{lo = lo, n = len(raw)}) or_return
	if len(b.key_slots) > 0 {
		key_slots_insert(b.key_slots, raw, idx)
	}
	return nil
}

@(private = "file", require_results)
scan_object_members :: proc(b: ^Grid_Builder, w: ^write.Tree, obj_at: tape.Node_Index, collect: bool) -> write.Error {
	oc := object_open(w, obj_at, b.alloc) or_return
	defer object_close(&oc)
	take_first := !collect && !oc.dsv && w.doc.format != nil && tape.read_dups(w.doc.format, .Default) == .First
	for j := 0; ; j += 1 {
		raw, val, more := object_next(b, w, &oc) or_return
		if !more {
			break
		}
		if collect {
			record_distinct_key(b, raw, j) or_return
		} else if col, found := find_key_col(b, raw, j); found {
			if !take_first || b.row_vals[col] == tape.NO_NODE {
				b.row_vals[col] = val
			}
		}
	}
	return nil
}

@(private = "file", require_results)
append_object_row :: proc(b: ^Grid_Builder, w: ^write.Tree, obj_at: tape.Node_Index) -> write.Error {
	for &v in b.row_vals {
		v = tape.NO_NODE
	}
	scan_object_members(b, w, obj_at, false) or_return
	for val in b.row_vals {
		if val == tape.NO_NODE {
			append_absent_cell(b) or_return
		} else {
			append_value_cell(b, w, val) or_return
		}
	}
	b.grid.rows += 1
	return nil
}

@(private = "file", require_results)
append_array_row :: proc(b: ^Grid_Builder, w: ^write.Tree, arr_at: tape.Node_Index, width: int) -> write.Error {
	end := tape.node_after(w.doc, arr_at)
	col := 0
	for at := arr_at + 1; at < end && col < width; at = tape.node_after(w.doc, at) {
		append_value_cell(b, w, at) or_return
		col += 1
	}
	for ; col < width; col += 1 {
		append_absent_cell(b) or_return
	}
	b.grid.rows += 1
	return nil
}

@(private = "file", require_results)
add_index_headers :: proc(b: ^Grid_Builder, count: int) -> write.Error {
	reserve(&b.grid.headers, count) or_return
	buf: [24]u8 = ---
	for i in 0 ..< count {
		append_raw_span(b, &b.grid.headers, strconv.write_int(buf[:], i64(i), 10)) or_return
	}
	return nil
}
