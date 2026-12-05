package parquet

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:math"
import "core:slice"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Pure-Odin Apache Parquet writer from any flat `tape.Document`.
// Supports UNCOMPRESSED, GZIP, and LZ4_RAW compression, configurable row groups, optional RLE_DICTIONARY encoding
// for string/binary columns, and per-row-group `Statistics` (`min_value`, `max_value`, `null_count`, `distinct_count`).

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error

Encode_Options :: struct {
	row_group_rows: int, // rows per RowGroup (0 = default 65,536)
	codec:          Compression_Codec, // .Uncompressed, .Gzip, or .Lz4_Raw
	use_dictionary: bool, // enable RLE_DICTIONARY for BYTE_ARRAY columns when cardinality is modest
	runner:         ^tape.Runner, // optional thread pool for parallel multi-RowGroup encoding
}

DEFAULT_ROW_GROUP_ROWS :: 65_536

@(private = "file", rodata)
PLAIN_ENCODINGS := [1]Encoding{.Plain}

@(private = "file", rodata)
DICT_ENCODINGS := [2]Encoding{.Plain, .Rle_Dictionary}

@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.Parquet,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	if spec > max(Spec) { return nil, {}, tape.Bad_Option{"spec"} }
	if enc.codec != .Uncompressed && enc.codec != .Gzip && enc.codec != .Lz4_Raw {
		return nil, {}, tape.Bad_Option{"codec"}
	}
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, {}, 4096); serr != nil {
		return nil, {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, opts, enc, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return nil, {}, err
	}
	text, err = ops_write.out_finish(&out)
	if err != nil { dropped = {} }
	return text, dropped, err
}

@(require_results)
write_to :: proc(
	sink: io.Writer,
	doc: ^tape.Document,
	spec := Spec.Parquet,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if sink.procedure == nil { return {}, tape.Bad_Option{"sink"} }
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	if enc.codec != .Uncompressed && enc.codec != .Gzip && enc.codec != .Lz4_Raw {
		return {}, tape.Bad_Option{"codec"}
	}
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, sink, 0); serr != nil {
		return {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, opts, enc, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return {}, err
	}
	_, err = ops_write.out_finish(&out)
	if err != nil { dropped = {} }
	return dropped, err
}

// ============================================================================
// Schema Inference from Flat `tape.Document`
// ============================================================================

@(private)
Col_Infer :: struct {
	name:        string,
	phys:        Physical_Type,
	is_utf8:     bool,
	unsigned:    bool,
	has_neg_int: bool,
	nullable:    bool,
	seen:        bool,
}

@(private = "file", require_results)
is_standard_decimal_format :: #force_inline proc "contextless" (f: ^tape.Format) -> bool {
	if f == nil || .Binary in f.caps || .Json_Numbers not_in f.caps {
		return false
	}
	if f.number == tape.number_strict {
		return true
	}
	id := f.id
	return (id >= tape.FORMAT_ID_JSON && id <= tape.FORMAT_ID_JSON + 2) ||
		(id >= tape.FORMAT_ID_DSV && id <= tape.FORMAT_ID_DSV + 2) ||
		(id >= tape.FORMAT_ID_TOML && id <= tape.FORMAT_ID_TOML + 1) ||
		(id >= tape.FORMAT_ID_YAML && id <= tape.FORMAT_ID_YAML + 1)
}

// Fast classification of short unheld ASCII decimal numbers (`1..18` bytes) during schema inference.
@(private = "file", require_results)
classify_short_text_number :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> (kind: spell.Number_Kind, is_neg: bool, ok: bool) #no_bounds_check {
	if t.spelling & (tape.NUMBER_KIND | tape.SPELLING_DECODE) != 0 {
		return {}, false, false
	}
	n := int(t.n)
	if n == 0 || n > 18 {
		return {}, false, false
	}
	b := src[t.lo:][:n]
	i := 0
	neg := false
	if b[0] == '-' {
		if n < 2 {
			return {}, false, false
		}
		neg = true
		i = 1
	}
	first := b[i]
	if first < '0' || first > '9' {
		return {}, false, false
	}
	i += 1
	if first == '0' {
		if i == n {
			return .Int, false, true
		}
		if b[i] != '.' {
			return {}, false, false
		}
	}
	has_dot := false
	for ; i < n; i += 1 {
		c := b[i]
		if c >= '0' && c <= '9' {
			continue
		}
		if c == '.' && !has_dot && i + 1 < n {
			has_dot = true
			continue
		}
		return {}, false, false
	}
	if has_dot {
		return .Float, neg, true
	}
	return .Int, neg, true
}

@(private = "file", require_results)
infer_merge_number_kind :: #force_inline proc(
	val: tape.Node_Index,
	nk: spell.Number_Kind,
	is_neg: bool,
	col: ^Col_Infer,
) -> Write_Error {
	#partial switch nk {
	case .Int:
		if is_neg { col.has_neg_int = true }
		if !col.seen {
			col.phys, col.unsigned, col.seen = .Int64, false, true
		} else if col.phys == .Int64 && col.unsigned {
			if is_neg {
				col.phys, col.unsigned = .Double, false
			}
		} else if col.phys != .Int64 && col.phys != .Double {
			return ops_write.Refused{val, .No_Spelling}
		}
	case .Uint:
		if !col.seen {
			col.phys, col.unsigned, col.seen = .Int64, true, true
		} else if col.phys == .Int64 && !col.unsigned {
			if col.has_neg_int {
				col.phys, col.unsigned = .Double, false
			} else {
				col.unsigned = true
			}
		} else if col.phys != .Int64 && col.phys != .Double {
			return ops_write.Refused{val, .No_Spelling}
		}
	case .Float:
		if !col.seen || col.phys == .Int64 {
			col.phys, col.unsigned, col.seen = .Double, false, true
		} else if col.phys != .Double {
			return ops_write.Refused{val, .No_Spelling}
		}
	case .Wide:
		return ops_write.Refused{val, .No_Spelling}
	}
	return nil
}

@(private, require_results)
read_key_into :: #force_inline proc(
	doc: ^tape.Document,
	r: tape.Reader,
	c: tape.Children,
	key: tape.Node_Index,
	scratch: ^[dynamic]u8,
) -> (s: string, err: Write_Error) {
	tok := tape.cell_key(r, c) if key == tape.NO_NODE else doc.nodes[key]
	text, st := tape.decode_text_into(doc, tok, scratch)
	if st == .Ok {
		return text, nil
	}
	if st == .Out_Of_Memory {
		return "", runtime.Allocator_Error.Out_Of_Memory
	}
	return "", ops_write.Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
}

@(private, require_results)
infer_parquet_columns :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	tab_tbl: ^tape.Table,
	tab_keys: []tape.Node,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (cols: []Col_Infer, err: Write_Error) {
	fast_text_num := .Held not_in doc.flags && is_standard_decimal_format(doc.format)
	list := make([dynamic]Col_Infer, 0, len(tab_keys) if tab_tbl != nil else 16, a)
	defer if err != nil {
		for c in list { delete(c.name, a) }
		delete(list)
	}

	if tab_tbl != nil && len(rows) > 0 {
		ncols := len(tab_keys)
		for htok in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, text_scratch)
			if st == .Out_Of_Memory { return nil, runtime.Allocator_Error.Out_Of_Memory }
			if st != .Ok { return nil, ops_write.Refused{0, .No_Spelling} }
			name_cp := strings.clone(hname, a) or_return
			if _, aerr := append(&list, Col_Infer{name = name_cp}); aerr != nil {
				delete(name_cp, a)
				return nil, aerr
			}
		}

		nodes := raw_data(doc.nodes)
		src := doc.src
		list_p := raw_data(list)
		max_cells := 0
		for row_at in rows {
			rn := nodes[row_at]
			if rn.kind != .Object {
				return nil, ops_write.Refused{row_at, .Not_A_Table}
			}
			if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
				return nil, ops_write.Refused{row_at, .Partial}
			}
			cells := min(max(int(rn.n) - 1, 0), ncols)
			if cells > max_cells {
				max_cells = cells
			}
			for j in 0 ..< cells {
				val := row_at + 1 + tape.Node_Index(j)
				col := &list_p[j]
				t := nodes[val]
				#partial switch t.kind {
				case .Null:
					col.nullable = true
				case .True, .False:
					if !col.seen {
						col.phys, col.seen = .Boolean, true
					} else if col.phys != .Boolean {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				case .Number:
					if fast_text_num {
						if nk, is_neg, ok := classify_short_text_number(src, t); ok {
							infer_merge_number_kind(val, nk, is_neg, col) or_return
							continue
						}
					}
					num, ok := tape.node_number(doc, val)
					if !ok || num.kind == .Wide { return nil, ops_write.Refused{val, .No_Spelling} }
					infer_merge_number_kind(val, num.kind, num.kind == .Int && i64(num.bits) < 0, col) or_return
				case .String, .Plain:
					if !col.seen {
						col.phys, col.is_utf8, col.seen = .Byte_Array, true, true
					} else if col.phys != .Byte_Array || !col.is_utf8 {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				case .Bytes:
					if !col.seen {
						col.phys, col.is_utf8, col.seen = .Byte_Array, false, true
					} else if col.phys != .Byte_Array || col.is_utf8 {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				case:
					return nil, ops_write.Refused{val, .Not_A_Table}
				}
			}
			for j in cells ..< ncols {
				list_p[j].nullable = true
			}
		}
		if max_cells < ncols {
			for j in max_cells ..< ncols {
				delete(list[j].name, a)
			}
			resize(&list, max_cells)
		}
	} else {
		seen_row := make([dynamic]bool, a)
		defer delete(seen_row)

		r := tape.Reader{doc = doc}
		for row_at, ri in rows {
			if doc.nodes[row_at].kind != .Object {
				return nil, ops_write.Refused{row_at, .Not_A_Table}
			}
			c, p, cerr := tape.children(r, row_at, a)
			if cerr != nil { return nil, cerr }
			if p != .Found { return nil, ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&c)

			prev_cols := len(list)
			if prev_cols > cap(seen_row) {
				if rerr := reserve(&seen_row, max(cap(seen_row) * 2, prev_cols, 16)); rerr != nil {
					return nil, rerr
				}
			}
			if rerr := resize(&seen_row, prev_cols); rerr != nil { return nil, rerr }
			for j in 0 ..< prev_cols { seen_row[j] = false }

			hint := 0
			for {
				key, val, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return nil, ops_write.Refused{row_at, .Partial} }
				kname := read_key_into(doc, r, c, key, text_scratch) or_return

				ci := -1
				if hint < len(list) && list[hint].name == kname {
					ci = hint
					hint += 1
				} else {
					for existing, j in list {
						if existing.name == kname {
							ci = j
							hint = j + 1
							break
						}
					}
				}
				if ci < 0 {
					name_cp := strings.clone(kname, a) or_return
					if _, aerr := append(&list, Col_Infer{name = name_cp, nullable = ri > 0}); aerr != nil {
						delete(name_cp, a)
						return nil, aerr
					}
					ci = len(list) - 1
					hint = len(list)
				} else if ci < len(seen_row) {
					seen_row[ci] = true
				}

				col := &list[ci]
				t := doc.nodes[val]
				#partial switch t.kind {
				case .Null:
					col.nullable = true
				case .True, .False:
					if !col.seen {
						col.phys, col.seen = .Boolean, true
					} else if col.phys != .Boolean {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				case .Number:
					if fast_text_num {
						if nk, is_neg, ok := classify_short_text_number(doc.src, t); ok {
							infer_merge_number_kind(val, nk, is_neg, col) or_return
							continue
						}
					}
					num, ok := tape.node_number(doc, val)
					if !ok || num.kind == .Wide { return nil, ops_write.Refused{val, .No_Spelling} }
					infer_merge_number_kind(val, num.kind, num.kind == .Int && i64(num.bits) < 0, col) or_return
				case .String, .Plain:
					if !col.seen {
						col.phys, col.is_utf8, col.seen = .Byte_Array, true, true
					} else if col.phys != .Byte_Array || !col.is_utf8 {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				case .Bytes:
					if !col.seen {
						col.phys, col.is_utf8, col.seen = .Byte_Array, false, true
					} else if col.phys != .Byte_Array || col.is_utf8 {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				case:
					return nil, ops_write.Refused{val, .Not_A_Table}
				}
			}
			for seen, j in seen_row {
				if !seen { list[j].nullable = true }
			}
		}
	}

	// Columns that saw only nulls default to optional `INT32` (Parquet has no physical null type).
	for &col in list {
		if !col.seen {
			col.phys = .Int32
			col.nullable = true
		}
	}
	shrink(&list)
	return list[:], nil
}

// ============================================================================
// Contiguous Arena-Backed RLE_DICTIONARY Builder (Zero Per-String Allocations)
// ============================================================================

@(private = "file")
Dict_Scratch :: struct {
	buf:     [dynamic]u8,  // PLAIN-encoded dictionary page: `[u32le len][bytes]...`
	offs:    [dynamic]u32, // byte offset in `buf` of each unique entry's 4-byte length prefix
	slots:   [dynamic]u32, // power-of-two open-addressed hash table (0 = empty, id + 1 = entry index)
	indices: [dynamic]u32, // per-row dictionary IDs
}

@(private = "file")
dict_scratch_init :: proc(ds: ^Dict_Scratch, a: runtime.Allocator) {
	ds^ = {}
	ds.buf.allocator = a
	ds.offs.allocator = a
	ds.slots.allocator = a
	ds.indices.allocator = a
}

@(private = "file")
dict_scratch_destroy :: proc(ds: ^Dict_Scratch) {
	delete(ds.buf)
	delete(ds.offs)
	delete(ds.slots)
	delete(ds.indices)
	ds^ = {}
}

@(private = "file")
dict_scratch_rehash :: proc(ds: ^Dict_Scratch, new_cap: int) -> runtime.Allocator_Error #no_bounds_check {
	if new_cap > cap(ds.slots) {
		reserve(&ds.slots, new_cap) or_return
	}
	non_zero_resize(&ds.slots, new_cap) or_return
	runtime.mem_zero(raw_data(ds.slots), new_cap * size_of(u32))

	mask := u32(new_cap - 1)
	slots := raw_data(ds.slots)
	buf := raw_data(ds.buf)
	offs := ds.offs[:]
	for off, id in offs {
		elen := u32(intrinsics.unaligned_load((^u32le)(buf[off:])))
		h := tape.text_hash(buf[off + 4:][:elen])
		for idx := h & mask; ; idx = (idx + 1) & mask {
			if slots[idx] == 0 {
				slots[idx] = u32(id) + 1
				break
			}
		}
	}
	return nil
}

@(private = "file", require_results)
dict_entry_str :: #force_inline proc "contextless" (buf: []u8, off: u32) -> string #no_bounds_check {
	p := raw_data(buf)[off:]
	n := u32(intrinsics.unaligned_load((^u32le)(p)))
	return string(p[4:][:n])
}

@(private = "file", require_results)
dict_scratch_intern :: #force_inline proc(ds: ^Dict_Scratch, s: string) -> (id: u32, err: Write_Error) #no_bounds_check {
	sb := transmute([]u8)s
	h := tape.text_hash(sb)
	mask := u32(len(ds.slots) - 1)
	slots := raw_data(ds.slots)
	buf := raw_data(ds.buf)
	offs := raw_data(ds.offs)

	for idx := h & mask; ; idx = (idx + 1) & mask {
		slot := slots[idx]
		if slot == 0 {
			new_id := u32(len(ds.offs))
			off_u64 := u64(len(ds.buf))
			if off_u64 + 4 + u64(len(sb)) > u64(max(i32)) {
				return 0, ops_write.Refused{0, .No_Spelling}
			}
			off := u32(off_u64)
			lraw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&lraw[0]), u32le(u32(len(sb))))
			append(&ds.buf, ..lraw[:]) or_return
			if len(sb) > 0 {
				append(&ds.buf, ..sb) or_return
			}
			append(&ds.offs, off) or_return
			slots[idx] = new_id + 1
			if len(ds.offs) * 2 >= len(ds.slots) {
				dict_scratch_rehash(ds, len(ds.slots) * 2) or_return
			}
			return new_id, nil
		}
		eid := slot - 1
		eoff := offs[eid]
		ep := buf[eoff:]
		elen := u32(intrinsics.unaligned_load((^u32le)(ep)))
		if int(elen) == len(sb) && string(ep[4:][:elen]) == s {
			return eid, nil
		}
	}
}

// ============================================================================
// Column Chunk Encoding (PLAIN + RLE_DICTIONARY + Statistics)
// ============================================================================

@(private)
write_doc_to_out :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	opts: Write_Options,
	enc: Encode_Options,
	a: runtime.Allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if doc == nil || len(doc.nodes) == 0 || u64(opts.node) >= u64(len(doc.nodes)) {
		return {}, ops_write.Refused{opts.node, .Not_A_Table}
	}
	root := opts.node
	rn := doc.nodes[root]
	if rn.role != .Value { return {}, tape.Bad_Option{"node"} }
	if rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, ops_write.Refused{root, .Partial}
	}

	// Detect `Tabular_Ext` once upfront for row pre-sizing, schema inference, and positional column access.
	tab_tbl_val: tape.Table
	tab_tbl: ^tape.Table
	tab_keys: []tape.Node
	if doc.ext != nil {
		if tab_ext, is_tab := &doc.ext.format.(tape.Tabular_Ext); is_tab {
			for tbl in tab_ext.tables {
				if tbl.node == root && tbl.width > 0 && tbl.keys_n == tbl.width && bool(tbl.unique_keys) &&
					int(tbl.keys_lo) + int(tbl.keys_n) <= len(tab_ext.keys) {
					tab_tbl_val = tbl
					tab_tbl = &tab_tbl_val
					tab_keys = tab_ext.keys[tbl.keys_lo:][:tbl.keys_n]
					break
				}
			}
		}
	}

	rows_hint := 1
	if rn.kind == .Array {
		if tab_tbl != nil {
			rows_hint = max(int(rn.n) / (int(tab_tbl.width) + 1), 16)
		} else {
			c_cnt := int(rn.spelling & tape.MAX_CHILDREN)
			rows_hint = c_cnt if c_cnt > 0 && c_cnt < int(tape.MAX_CHILDREN) else 64
		}
	}
	rows := make([dynamic]tape.Node_Index, 0, rows_hint, a)
	defer delete(rows)
	r := tape.Reader{doc = doc}
	if rn.kind == .Array {
		c, p, cerr := tape.children(r, root, a)
		if cerr != nil { return {}, cerr }
		if p != .Found { return {}, ops_write.Refused{root, .Partial} }
		defer tape.destroy_children(&c)
		for {
			_, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return {}, ops_write.Refused{root, .Partial} }
			if doc.nodes[val].kind != .Object {
				return {}, ops_write.Refused{val, .Not_A_Table}
			}
			append(&rows, val) or_return
		}
	} else if rn.kind == .Object {
		append(&rows, root) or_return
	} else {
		return {}, ops_write.Refused{root, .Not_A_Table}
	}

	text_scratch := make([dynamic]u8, 0, 256, a)
	defer delete(text_scratch)

	inferred := infer_parquet_columns(doc, rows[:], tab_tbl, tab_keys, &text_scratch, a) or_return
	defer {
		for c in inferred { delete(c.name, a) }
		delete(inferred, a)
	}
	if opts.sort_keys && len(inferred) > 1 {
		slice.sort_by(inferred, proc(a, b: Col_Infer) -> bool { return a.name < b.name })
	}

	ncols := len(inferred)
	schema := make([]Schema_Element, 1 + ncols, a) or_return
	defer delete(schema, a)
	path_names := make([]string, ncols, a) or_return
	defer delete(path_names, a)
	schema[0] = {
		name         = "schema",
		repetition   = .None,
		converted    = .None,
		num_children = i32(ncols),
		has_children = true,
	}
	for &inf, ci in inferred {
		path_names[ci] = inf.name
		se := Schema_Element{
			name       = inf.name,
			has_type   = true,
			phys_type  = inf.phys,
			repetition = .Optional if inf.nullable else .Required,
			converted  = .None,
		}
		if inf.phys == .Byte_Array && inf.is_utf8 {
			se.converted = .Utf8
			se.logical = {kind = .String}
		} else if inf.phys == .Int64 && inf.unsigned {
			se.converted = .Uint_64
			se.logical = {kind = .Integer, bit_width = 64, is_signed = false}
		}
		schema[1 + ci] = se
	}

	// Build O(1) column index map into tabular rows when available.
	tab_col_map: []int
	has_tab := false
	if tab_tbl != nil && ncols > 0 {
		tmap, tmerr := make([]int, ncols, a)
		if tmerr != nil { return {}, tmerr }
		all_fit := true
		for &inf, ci in inferred {
			tmap[ci] = -1
			for htok, hi in tab_keys {
				hname, st := tape.decode_text_into(doc, htok, &text_scratch)
				if st == .Out_Of_Memory {
					delete(tmap, a)
					return {}, runtime.Allocator_Error.Out_Of_Memory
				}
				if st != .Ok {
					all_fit = false
					break
				}
				if hname == inf.name {
					tmap[ci] = hi
					break
				}
			}
			if !all_fit { break }
		}
		if all_fit {
			tab_col_map = tmap
			has_tab = true
		} else {
			delete(tmap, a)
		}
	}
	defer delete(tab_col_map, a)

	// Leading magic `"PAR1"`.
	ops_write.put(out, transmute([]u8)string(MAGIC))
	file_pos := i64(4)

	rg_size := enc.row_group_rows if enc.row_group_rows > 0 else DEFAULT_ROW_GROUP_ROWS
	n_rgs := (len(rows) + rg_size - 1) / rg_size if len(rows) > 0 else 0
	row_groups := make([dynamic]Row_Group, 0, n_rgs, a)
	defer {
		for rg in row_groups {
			for cc in rg.columns {
				delete(cc.meta_data.statistics.min_value, a)
				delete(cc.meta_data.statistics.max_value, a)
			}
			delete(rg.columns, a)
		}
		delete(row_groups)
	}

	tab_stride := tape.Node_Index(tab_tbl.width + 1) if has_tab else 0

	if enc.runner != nil && enc.runner.threads > 0 && n_rgs >= 2 {
		write_row_groups_parallel(
			out,
			&file_pos,
			&row_groups,
			doc,
			rows[:],
			rg_size,
			n_rgs,
			schema,
			inferred,
			path_names,
			enc,
			has_tab,
			tab_tbl,
			tab_col_map,
			tab_stride,
			a,
		) or_return
		tw: Thrift_Writer
		tw_init(&tw, a)
		defer tw_destroy(&tw)
		fmd := File_Meta_Data{
			version    = 2,
			schema     = schema,
			num_rows   = i64(len(rows)),
			row_groups = row_groups[:],
			created_by = "stury",
		}
		encode_file_meta_data(&tw, &fmd)
		if tw.err != nil { return {}, tw.err }
		ops_write.put(out, tw.buf[:])
		flen: [4]u8 = ---
		intrinsics.unaligned_store((^u32le)(&flen[0]), u32le(u32(len(tw.buf))))
		ops_write.put(out, flen[:])
		ops_write.put(out, transmute([]u8)string(MAGIC))
		if out.err != nil { return {}, out.err }
		return doc.present, nil
	}

	first_rg_rows := min(rg_size, len(rows))
	comp_scratch := make([dynamic]u8, a)
	defer delete(comp_scratch)
	page_buf := make([dynamic]u8, 0, first_rg_rows * 8, a)
	defer delete(page_buf)
	def_levels := make([dynamic]u32, a)
	defer delete(def_levels)
	def_rle := make([dynamic]u8, a)
	defer delete(def_rle)
	vals_scratch := make([dynamic]tape.Node_Index, 0, first_rg_rows, a)
	defer delete(vals_scratch)
	dict_scratch: Dict_Scratch
	dict_scratch_init(&dict_scratch, a)
	defer dict_scratch_destroy(&dict_scratch)
	tw: Thrift_Writer
	tw_init(&tw, a)
	defer tw_destroy(&tw)

	for start := 0; start < len(rows); start += rg_size {
		end := min(start + rg_size, len(rows))
		rg_rows := end - start
		rg_start_off := file_pos

		chunks := make([]Column_Chunk, ncols, a) or_return
		rg := Row_Group{
			columns     = chunks,
			num_rows    = i64(rg_rows),
			file_offset = rg_start_off,
		}
		if _, aerr := append(&row_groups, rg); aerr != nil {
			delete(chunks, a)
			return {}, aerr
		}
		cur_rg := &row_groups[len(row_groups) - 1]

		// Verify whether every row in this row group is a uniform fixed-stride tabular row.
		uniform_tab := has_tab && rg_rows > 0
		if uniform_tab {
			expected := tab_tbl.first_row + tape.Node_Index(start) * tab_stride
			nodes := raw_data(doc.nodes)
			#no_bounds_check for ri in start ..< end {
				row_at := rows[ri]
				if row_at != expected || tape.Node_Index(nodes[row_at].n) != tab_stride {
					uniform_tab = false
					break
				}
				expected += tab_stride
			}
		}

		for &inf, ci in inferred {
			se := &schema[1 + ci]
			tci := tab_col_map[ci] if has_tab else -1
			cc := write_column_chunk(
				out,
				&file_pos,
				doc,
				r,
				rows[start:end],
				se,
				inf,
				path_names[ci:ci + 1],
				enc.codec,
				enc.use_dictionary,
				uniform_tab,
				tci,
				tab_stride,
				&vals_scratch,
				&dict_scratch,
				&text_scratch,
				&tw,
				&page_buf,
				&comp_scratch,
				&def_levels,
				&def_rle,
				a,
			) or_return
			cur_rg.columns[ci] = cc
			cur_rg.total_byte_size += cc.meta_data.total_uncompressed_size
			cur_rg.total_compressed_size += cc.meta_data.total_compressed_size
			if out.err != nil { return {}, out.err }
		}
	}

	// Write Thrift Compact `FileMetaData` footer + u32le length + `"PAR1"`.
	fmd := File_Meta_Data{
		version    = 2,
		schema     = schema,
		num_rows   = i64(len(rows)),
		row_groups = row_groups[:],
		created_by = "stury",
	}
	tw_reset(&tw)
	encode_file_meta_data(&tw, &fmd)
	if tw.err != nil { return {}, tw.err }

	ops_write.put(out, tw.buf[:])
	flen: [4]u8 = ---
	intrinsics.unaligned_store((^u32le)(&flen[0]), u32le(u32(len(tw.buf))))
	ops_write.put(out, flen[:])
	ops_write.put(out, transmute([]u8)string(MAGIC))
	if out.err != nil { return {}, out.err }
	return doc.present, nil
}

// Encodes and compresses each RowGroup in parallel into private buffers, then stitches sequentially
// into `out` with rebased file offsets for byte-for-byte parity with serial `write_doc_to_out`.
@(private, require_results)
write_row_groups_parallel :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	row_groups: ^[dynamic]Row_Group,
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	rg_size: int,
	n_rgs: int,
	schema: []Schema_Element,
	inferred: []Col_Infer,
	path_names: []string,
	enc: Encode_Options,
	has_tab: bool,
	tab_tbl: ^tape.Table,
	tab_col_map: []int,
	tab_stride: tape.Node_Index,
	a: runtime.Allocator,
) -> Write_Error {
	Par_Write_RG :: struct {
		out: ops_write.Out,
		rg:  Row_Group,
		err: Write_Error,
	}

	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, a)
	w_alloc := hook.locked_allocator(&locked)

	results, rerr := make([]Par_Write_RG, n_rgs, a)
	if rerr != nil { return rerr }
	defer {
		for &rr in results {
			ops_write.out_drop(&rr.out)
			for cc in rr.rg.columns {
				delete(cc.meta_data.statistics.min_value, a)
				delete(cc.meta_data.statistics.max_value, a)
			}
			delete(rr.rg.columns, a)
		}
		delete(results, a)
	}

	Par_Write_Ctx :: struct {
		doc:         ^tape.Document,
		rows:        []tape.Node_Index,
		rg_size:     int,
		schema:      []Schema_Element,
		inferred:    []Col_Infer,
		path_names:  []string,
		enc:         Encode_Options,
		has_tab:     bool,
		tab_tbl:     ^tape.Table,
		tab_col_map: []int,
		tab_stride:  tape.Node_Index,
		results:     []Par_Write_RG,
		allocator:   runtime.Allocator,
	}

	wctx := Par_Write_Ctx{
		doc         = doc,
		rows        = rows,
		rg_size     = rg_size,
		schema      = schema,
		inferred    = inferred,
		path_names  = path_names,
		enc         = enc,
		has_tab     = has_tab,
		tab_tbl     = tab_tbl,
		tab_col_map = tab_col_map,
		tab_stride  = tab_stride,
		results     = results,
		allocator   = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, rgi: int) {
		c := (^Par_Write_Ctx)(raw_ctx)
		res := &c.results[rgi]
		start := rgi * c.rg_size
		end := min(start + c.rg_size, len(c.rows))
		rg_rows := end - start
		ncols := len(c.inferred)

		if serr := ops_write.out_start(&res.out, c.allocator, {}, 4096); serr != nil {
			res.err = serr
			return
		}
		chunks, cerr := make([]Column_Chunk, ncols, c.allocator)
		if cerr != nil {
			res.err = cerr
			return
		}
		res.rg = Row_Group{
			columns  = chunks,
			num_rows = i64(rg_rows),
		}

		comp_scratch := make([dynamic]u8, c.allocator)
		defer delete(comp_scratch)
		page_buf := make([dynamic]u8, 0, rg_rows * 8, c.allocator)
		defer delete(page_buf)
		def_levels := make([dynamic]u32, c.allocator)
		defer delete(def_levels)
		def_rle := make([dynamic]u8, c.allocator)
		defer delete(def_rle)
		vals_scratch := make([dynamic]tape.Node_Index, 0, rg_rows, c.allocator)
		defer delete(vals_scratch)
		text_scratch := make([dynamic]u8, 0, 256, c.allocator)
		defer delete(text_scratch)
		dict_scratch: Dict_Scratch
		dict_scratch_init(&dict_scratch, c.allocator)
		defer dict_scratch_destroy(&dict_scratch)
		tw: Thrift_Writer
		tw_init(&tw, c.allocator)
		defer tw_destroy(&tw)

		uniform_tab := c.has_tab && rg_rows > 0
		if uniform_tab {
			expected := c.tab_tbl.first_row + tape.Node_Index(start) * c.tab_stride
			nodes := raw_data(c.doc.nodes)
			#no_bounds_check for ri in start ..< end {
				row_at := c.rows[ri]
				if row_at != expected || tape.Node_Index(nodes[row_at].n) != c.tab_stride {
					uniform_tab = false
					break
				}
				expected += c.tab_stride
			}
		}

		r := tape.Reader{doc = c.doc}
		local_pos := i64(0)
		for &inf, ci in c.inferred {
			se := &c.schema[1 + ci]
			tci := c.tab_col_map[ci] if c.has_tab else -1
			cc, werr := write_column_chunk(
				&res.out,
				&local_pos,
				c.doc,
				r,
				c.rows[start:end],
				se,
				inf,
				c.path_names[ci:ci + 1],
				c.enc.codec,
				c.enc.use_dictionary,
				uniform_tab,
				tci,
				c.tab_stride,
				&vals_scratch,
				&dict_scratch,
				&text_scratch,
				&tw,
				&page_buf,
				&comp_scratch,
				&def_levels,
				&def_rle,
				c.allocator,
			)
			if werr != nil {
				res.err = werr
				return
			}
			res.rg.columns[ci] = cc
			res.rg.total_byte_size += cc.meta_data.total_uncompressed_size
			res.rg.total_compressed_size += cc.meta_data.total_compressed_size
			if res.out.err != nil {
				res.err = res.out.err
				return
			}
		}
	}

	tape.fan_each(enc.runner, n_rgs, worker, &wctx)

	for &rr in results {
		if rr.err != nil {
			return rr.err
		}
	}

	for &rr in results {
		rg_base := file_pos^
		if rr.out.cursor > 0 {
			ops_write.put(out, rr.out.buf[:rr.out.cursor])
			if out.err != nil { return out.err }
			file_pos^ += i64(rr.out.cursor)
		}
		ops_write.out_drop(&rr.out)

		rr.rg.file_offset = rg_base
		for &cc in rr.rg.columns {
			cc.file_offset += rg_base
			cc.meta_data.data_page_offset += rg_base
			if cc.meta_data.has_dictionary_page {
				cc.meta_data.dictionary_page_offset += rg_base
			}
		}
		if _, aerr := append(row_groups, rr.rg); aerr != nil {
			return aerr
		}
		rr.rg.columns = nil // ownership transferred to `row_groups`
	}
	return nil
}

@(private, require_results)
write_column_chunk :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	doc: ^tape.Document,
	r: tape.Reader,
	rows: []tape.Node_Index,
	se: ^Schema_Element,
	inf: Col_Infer,
	path_slice: []string,
	codec: Compression_Codec,
	use_dictionary: bool,
	uniform_tab: bool,
	tab_col_idx: int,
	tab_stride: tape.Node_Index,
	vals: ^[dynamic]tape.Node_Index,
	ds: ^Dict_Scratch,
	text_scratch: ^[dynamic]u8,
	tw: ^Thrift_Writer,
	page_buf: ^[dynamic]u8,
	comp_scratch: ^[dynamic]u8,
	def_levels: ^[dynamic]u32,
	def_rle: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (cc: Column_Chunk, err: Write_Error) {
	nv := len(rows)
	is_optional := se.repetition == .Optional
	clear(def_levels)
	clear(def_rle)
	clear(page_buf)
	clear(vals)

	if is_optional {
		if nv > cap(def_levels^) {
			reserve(def_levels, nv) or_return
		}
		non_zero_resize(def_levels, nv) or_return
	}
	if nv > cap(vals^) {
		reserve(vals, nv) or_return
	}

	// Gather non-null column cell indices (O(1) positional stride on uniform tabular row groups).
	null_count := i64(0)
	nodes := raw_data(doc.nodes)
	if uniform_tab && tab_col_idx >= 0 {
		at := rows[0] + 1 + tape.Node_Index(tab_col_idx)
		if !is_optional {
			non_zero_resize(vals, nv) or_return
			vp := raw_data(vals^)
			#no_bounds_check for i in 0 ..< nv {
				vp[i] = at
				at += tab_stride
			}
		} else {
			non_zero_resize(vals, nv) or_return
			vp := raw_data(vals^)
			dp := raw_data(def_levels^)
			wn := 0
			#no_bounds_check for i in 0 ..< nv {
				if nodes[at].kind == .Null {
					null_count += 1
					dp[i] = 0
				} else {
					dp[i] = 1
					vp[wn] = at
					wn += 1
				}
				at += tab_stride
			}
			non_zero_resize(vals, wn) or_return
		}
	} else {
		for row_at, i in rows {
			v, p := tape.member(r, row_at, inf.name)
			if p != .Found || nodes[v].kind == .Null {
				null_count += 1
				if is_optional { def_levels[i] = 0 }
			} else {
				if is_optional { def_levels[i] = 1 }
				append(vals, v) or_return
			}
		}
	}

	// Build Statistics (`min_value`, `max_value`, `null_count`).
	st := Statistics{has_null_count = true, null_count = null_count}
	defer if err != nil {
		delete(st.min_value, a)
		delete(st.max_value, a)
	}

	chunk_start := file_pos^
	has_dict := false
	dict_off := i64(0)
	total_uncomp := i64(0)
	total_comp := i64(0)
	data_enc := Encoding.Plain

	// Optional RLE_DICTIONARY encoding for `BYTE_ARRAY` columns (contiguous arena, zero per-string allocs).
	if use_dictionary && se.phys_type == .Byte_Array && len(vals^) > 0 {
		clear(&ds.buf)
		clear(&ds.offs)
		clear(&ds.indices)
		if len(vals^) > cap(ds.indices) {
			reserve(&ds.indices, len(vals^)) or_return
		}
		init_slots := max(len(ds.slots), 256)
		if init_slots > 65536 {
			init_slots = 1024
		}
		if init_slots > cap(ds.slots) {
			reserve(&ds.slots, init_slots) or_return
		}
		non_zero_resize(&ds.slots, init_slots) or_return
		runtime.mem_zero(raw_data(ds.slots), init_slots * size_of(u32))

		non_zero_resize(&ds.indices, len(vals^)) or_return
		idx_dst := raw_data(ds.indices)
		not_held := .Held not_in doc.flags
		src := doc.src

		for v, vi in vals^ {
			t := nodes[v]
			s: string
			if not_held && t.spelling & tape.SPELLING_DECODE == 0 && (t.kind == .String || t.kind == .Plain || t.kind == .Bytes) {
				s = string(src[t.lo:][:t.n])
			} else {
				decoded, dst := tape.decode_text_into(doc, v, text_scratch)
				if dst == .Out_Of_Memory { return {}, runtime.Allocator_Error.Out_Of_Memory }
				if dst != .Ok { return {}, ops_write.Refused{v, .No_Spelling} }
				s = decoded
			}
			id := dict_scratch_intern(ds, s) or_return
			idx_dst[vi] = id
		}

		ndict := len(ds.offs)
		if ndict > 0 {
			mn_off := ds.offs[0]
			mx_off := ds.offs[0]
			mn_s := dict_entry_str(ds.buf[:], mn_off)
			mx_s := dict_entry_str(ds.buf[:], mx_off)
			for off in ds.offs[1:] {
				es := dict_entry_str(ds.buf[:], off)
				if es < mn_s {
					mn_s = es
					mn_off = off
				}
				if es > mx_s {
					mx_s = es
					mx_off = off
				}
			}
			st.min_value = clone_bytes(transmute([]u8)dict_entry_str(ds.buf[:], mn_off), a) or_return
			st.max_value = clone_bytes(transmute([]u8)dict_entry_str(ds.buf[:], mx_off), a) or_return
			st.has_min, st.has_max = true, true
			st.has_distinct = true
			st.distinct_count = i64(ndict)
		}

		// `ds.buf` is already the PLAIN-encoded Dictionary Page.
		dict_comp := compress_page(comp_scratch, codec, ds.buf[:], a) or_return
		if len(ds.buf) > int(max(i32)) || len(dict_comp) > int(max(i32)) || ndict > int(max(i32)) {
			return {}, ops_write.Refused{0, .No_Spelling}
		}
		dph := Page_Header{
			type                   = .Dictionary_Page,
			uncompressed_page_size = i32(len(ds.buf)),
			compressed_page_size   = i32(len(dict_comp)),
			has_dict               = true,
			dict                   = {num_values = i32(ndict), encoding = .Plain},
		}
		tw_reset(tw)
		encode_page_header(tw, &dph)
		if tw.err != nil { return {}, tw.err }

		dict_off = file_pos^
		has_dict = true
		ops_write.put(out, tw.buf[:])
		ops_write.put(out, dict_comp)
		file_pos^ += i64(len(tw.buf) + len(dict_comp))
		total_uncomp += i64(len(tw.buf) + len(ds.buf))
		total_comp += i64(len(tw.buf) + len(dict_comp))

		// Build Data Page payload: [optional def levels] + [1B bit_width] + [RLE indices].
		if is_optional {
			rle_encode(def_rle, def_levels[:], 1) or_return
			dl_raw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&dl_raw[0]), u32le(u32(len(def_rle^))))
			append(page_buf, ..dl_raw[:]) or_return
			append(page_buf, ..def_rle[:]) or_return
		}
		bw := bit_width_for(u32(max(ndict - 1, 0)))
		append(page_buf, bw) or_return
		rle_encode(page_buf, ds.indices[:], bw) or_return
		data_enc = .Rle_Dictionary
	} else {
		// PLAIN Data Page payload.
		if is_optional {
			rle_encode(def_rle, def_levels[:], 1) or_return
			dl_raw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&dl_raw[0]), u32le(u32(len(def_rle^))))
			append(page_buf, ..dl_raw[:]) or_return
			append(page_buf, ..def_rle[:]) or_return
		}
		encode_plain_column_values(doc, vals[:], se, inf, page_buf, &st, text_scratch, a) or_return
		data_enc = .Plain
	}

	data_comp := compress_page(comp_scratch, codec, page_buf[:], a) or_return
	if len(page_buf^) > int(max(i32)) || len(data_comp) > int(max(i32)) || nv > int(max(i32)) {
		return {}, ops_write.Refused{0, .No_Spelling}
	}
	ph := Page_Header{
		type                   = .Data_Page,
		uncompressed_page_size = i32(len(page_buf^)),
		compressed_page_size   = i32(len(data_comp)),
		has_data_v1            = true,
		data_v1 = {
			num_values                = i32(nv),
			encoding                  = data_enc,
			definition_level_encoding = .Rle,
			repetition_level_encoding = .Rle,
		},
	}
	tw_reset(tw)
	encode_page_header(tw, &ph)
	if tw.err != nil { return {}, tw.err }

	data_off := file_pos^
	ops_write.put(out, tw.buf[:])
	ops_write.put(out, data_comp)
	file_pos^ += i64(len(tw.buf) + len(data_comp))
	total_uncomp += i64(len(tw.buf) + len(page_buf^))
	total_comp += i64(len(tw.buf) + len(data_comp))

	encs := DICT_ENCODINGS[:] if has_dict else PLAIN_ENCODINGS[:]
	cc = Column_Chunk{
		file_offset = chunk_start,
		has_meta    = true,
		meta_data = {
			phys_type               = se.phys_type,
			encodings               = encs,
			path_in_schema          = path_slice,
			codec                   = codec,
			num_values              = i64(nv),
			total_uncompressed_size = total_uncomp,
			total_compressed_size   = total_comp,
			data_page_offset        = data_off,
			dictionary_page_offset  = dict_off,
			has_dictionary_page     = has_dict,
			statistics              = st,
			has_statistics          = true,
		},
	}
	return cc, nil
}

@(private, require_results)
encode_plain_column_values :: proc(
	doc: ^tape.Document,
	vals: []tape.Node_Index,
	se: ^Schema_Element,
	inf: Col_Infer,
	out: ^[dynamic]u8,
	st: ^Statistics,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error #no_bounds_check {
	if len(vals) == 0 { return nil }
	nodes := raw_data(doc.nodes)
	src := doc.src
	not_held := .Held not_in doc.flags
	strict_num := not_held && doc.format.number == tape.number_strict

	#partial switch se.phys_type {
	case .Boolean:
		nbytes := (len(vals) + 7) >> 3
		base := len(out^)
		if base + nbytes > cap(out^) {
			reserve(out, base + nbytes) or_return
		}
		non_zero_resize(out, base + nbytes) or_return
		dst := raw_data(out^)[base:]
		runtime.mem_zero(dst, nbytes)
		has_false, has_true := false, false
		for v, i in vals {
			if nodes[v].kind == .True {
				dst[i >> 3] |= u8(1) << uint(i & 7)
				has_true = true
			} else {
				has_false = true
			}
		}
		mn := [1]u8{0 if has_false else 1}
		mx := [1]u8{1 if has_true else 0}
		st.min_value = clone_bytes(mn[:], a) or_return
		st.max_value = clone_bytes(mx[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Int32:
		base := len(out^)
		need := len(vals) * 4
		if base + need > cap(out^) {
			reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		mn, mx := max(i32), min(i32)
		for v, i in vals {
			num: spell.Number
			ok: bool
			if strict_num {
				t := nodes[v]
				if t.kind == .Number {
					num, ok = spell.number_strict(src, t.lo, t.lo + u64(t.n))
				}
			} else {
				num, ok = tape.node_number(doc, v)
			}
			if !ok || num.kind != .Int { return ops_write.Refused{v, .No_Spelling} }
			x := i32(i64(num.bits))
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i32le)(dst[i * 4:]), i32le(x))
		}
		mn_b, mx_b: [4]u8 = ---, ---
		intrinsics.unaligned_store((^i32le)(&mn_b[0]), i32le(mn))
		intrinsics.unaligned_store((^i32le)(&mx_b[0]), i32le(mx))
		st.min_value = clone_bytes(mn_b[:], a) or_return
		st.max_value = clone_bytes(mx_b[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Int64:
		base := len(out^)
		need := len(vals) * 8
		if base + need > cap(out^) {
			reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		if inf.unsigned {
			dst := raw_data(out^)[base:]
			mn, mx := max(u64), u64(0)
			for v, i in vals {
				num: spell.Number
				ok: bool
				if strict_num {
					t := nodes[v]
					if t.kind == .Number {
						num, ok = spell.number_strict(src, t.lo, t.lo + u64(t.n))
					}
				} else {
					num, ok = tape.node_number(doc, v)
				}
				if !ok || (num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0)) { return ops_write.Refused{v, .No_Spelling} }
				x := num.bits
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^u64le)(dst[i * 8:]), u64le(x))
			}
			mn_b, mx_b: [8]u8 = ---, ---
			intrinsics.unaligned_store((^u64le)(&mn_b[0]), u64le(mn))
			intrinsics.unaligned_store((^u64le)(&mx_b[0]), u64le(mx))
			st.min_value = clone_bytes(mn_b[:], a) or_return
			st.max_value = clone_bytes(mx_b[:], a) or_return
			st.has_min, st.has_max = true, true
			return nil
		}
		dst := raw_data(out^)[base:]
		mn, mx := max(i64), min(i64)
		for v, i in vals {
			num: spell.Number
			ok: bool
			if strict_num {
				t := nodes[v]
				if t.kind == .Number {
					num, ok = spell.number_strict(src, t.lo, t.lo + u64(t.n))
				}
			} else {
				num, ok = tape.node_number(doc, v)
			}
			if !ok || num.kind != .Int { return ops_write.Refused{v, .No_Spelling} }
			x := i64(num.bits)
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i64le)(dst[i * 8:]), i64le(x))
		}
		mn_b, mx_b: [8]u8 = ---, ---
		intrinsics.unaligned_store((^i64le)(&mn_b[0]), i64le(mn))
		intrinsics.unaligned_store((^i64le)(&mx_b[0]), i64le(mx))
		st.min_value = clone_bytes(mn_b[:], a) or_return
		st.max_value = clone_bytes(mx_b[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Double:
		base := len(out^)
		need := len(vals) * 8
		if base + need > cap(out^) {
			reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		has_mm := false
		mn, mx: f64
		has_nan := false
		for v, i in vals {
			num: spell.Number
			ok: bool
			if strict_num {
				t := nodes[v]
				if t.kind == .Number {
					num, ok = spell.number_strict(src, t.lo, t.lo + u64(t.n))
				}
			} else {
				num, ok = tape.node_number(doc, v)
			}
			if !ok { return ops_write.Refused{v, .No_Spelling} }
			fv: f64
			switch num.kind {
			case .Int:   fv = f64(i64(num.bits))
			case .Uint:  fv = f64(num.bits)
			case .Float: fv = transmute(f64)num.bits
			case .Wide:  return ops_write.Refused{v, .No_Spelling}
			}
			if math.is_nan(fv) {
				has_nan = true
			} else if !has_mm {
				mn, mx, has_mm = fv, fv, true
			} else {
				if fv < mn { mn = fv }
				if fv > mx { mx = fv }
			}
			intrinsics.unaligned_store((^u64le)(dst[i * 8:]), u64le(transmute(u64)fv))
		}
		if has_mm && !has_nan {
			if mn == 0 { mn = -0.0 }
			if mx == 0 { mx = +0.0 }
			mn_b, mx_b: [8]u8 = ---, ---
			intrinsics.unaligned_store((^u64le)(&mn_b[0]), u64le(transmute(u64)mn))
			intrinsics.unaligned_store((^u64le)(&mx_b[0]), u64le(transmute(u64)mx))
			st.min_value = clone_bytes(mn_b[:], a) or_return
			st.max_value = clone_bytes(mx_b[:], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil

	case .Byte_Array:
		has_mm := false
		mn_off, mn_len := 0, 0
		mx_off, mx_len := 0, 0
		lraw: [4]u8 = ---
		for v in vals {
			t := nodes[v]
			s: string
			if not_held && t.spelling & tape.SPELLING_DECODE == 0 && (t.kind == .String || t.kind == .Plain || t.kind == .Bytes) {
				s = string(src[t.lo:][:t.n])
			} else {
				decoded, dst := tape.decode_text_into(doc, v, text_scratch)
				if dst == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
				if dst != .Ok { return ops_write.Refused{v, .No_Spelling} }
				s = decoded
			}
			intrinsics.unaligned_store((^u32le)(&lraw[0]), u32le(u32(len(s))))
			append(out, ..lraw[:]) or_return
			str_off := len(out^)
			if len(s) > 0 {
				append(out, ..transmute([]u8)s) or_return
			}
			if !has_mm {
				mn_off, mn_len = str_off, len(s)
				mx_off, mx_len = str_off, len(s)
				has_mm = true
			} else {
				mn_cur := string(out[mn_off:][:mn_len])
				mx_cur := string(out[mx_off:][:mx_len])
				if s < mn_cur {
					mn_off, mn_len = str_off, len(s)
				}
				if s > mx_cur {
					mx_off, mx_len = str_off, len(s)
				}
			}
		}
		if has_mm {
			st.min_value = clone_bytes(out[mn_off:][:mn_len], a) or_return
			st.max_value = clone_bytes(out[mx_off:][:mx_len], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil
	}
	return ops_write.Refused{0, .No_Spelling}
}
