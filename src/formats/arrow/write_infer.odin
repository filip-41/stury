package arrow

import "base:intrinsics"
import "base:runtime"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Document -> Apache Arrow `Schema` inference for flat (`Tabular_Ext`) and nested `tape.Document`s.

@(private)
Inferred_Field :: struct {
	name:       string,
	kind:       Type_Kind,
	num:        tape.Number_Domain,
	date_kind:  tape.Date_Kind,
	date_mixed: bool,
	nullable:   bool,
	seen:       bool,
	// For List (1 elem) or Struct (named subfields):
	elem:     ^Inferred_Field,
	children: [dynamic]^Inferred_Field,
}

@(private)
destroy_inferred_field :: proc(f: ^Inferred_Field, a: runtime.Allocator) {
	if f == nil { return }
	delete(f.name, a)
	destroy_inferred_field(f.elem, a)
	for c in f.children {
		destroy_inferred_field(c, a)
	}
	delete(f.children)
	free(f, a)
}

@(private, require_results)
alloc_inferred_field :: proc(name: string, nullable: bool, a: runtime.Allocator) -> (^Inferred_Field, runtime.Allocator_Error) {
	nf, aerr := new(Inferred_Field, a)
	if aerr != nil || nf == nil {
		return nil, aerr if aerr != nil else .Out_Of_Memory
	}
	nname: string
	if len(name) > 0 {
		cl, cerr := strings.clone(name, a)
		if cerr != nil || len(cl) != len(name) || raw_data(cl) == nil {
			delete(cl, a)
			free(nf, a)
			return nil, cerr if cerr != nil else .Out_Of_Memory
		}
		nname = cl
	}
	nf.name = nname
	nf.kind = .Null
	nf.nullable = nullable
	nf.children.allocator = a
	return nf, nil
}

@(private, require_results)
infer_arrow_node_date_kind :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> tape.Date_Kind {
	if .Dates not_in doc.flags {
		return .None
	}
	dk := tape.date_kind(doc, at)
	if dk == .None {
		return .None
	}
	// Verify spelling parses cleanly for the tagged kind before upgrading the Arrow column type.
	buf: [64]u8 = ---
	s, ok := tape.node_text(doc, at, buf[:])
	if !ok {
		return .None
	}
	switch dk {
	case .None:
		return .None
	case .Local_Date:
		d, dok := spell.parse_date_days(s)
		return .Local_Date if (dok && d >= i64(min(i32)) && d <= i64(max(i32))) else .None
	case .Local_Time:
		_, _, tok := spell.parse_time_of_day(s, 6)
		return .Local_Time if tok else .None
	case .Local_Datetime:
		_, _, tok := spell.parse_timestamp(s, 6)
		return .Local_Datetime if tok else .None
	case .Datetime:
		_, _, tok := spell.parse_timestamp(s, 6)
		return .Datetime if tok else .None
	}
	return .None
}
@(private = "file", require_results)
infer_merge_number :: #force_inline proc(
	doc: ^tape.Document,
	src: []u8,
	at: tape.Node_Index,
	t: tape.Node,
	fast_text_num: bool,
	dst: ^Inferred_Field,
) -> Write_Error {
	cur := dst.num
	if intrinsics.expect(cur == .None && dst.seen, false) {
		return ops_write.Refused{at, .No_Spelling}
	}
	next, ok := tape.widen_number_node(cur, doc, src, at, t, fast_text_num)
	if intrinsics.expect(!ok, false) {
		return ops_write.Refused{at, .No_Spelling}
	}
	if intrinsics.expect(next != cur, false) {
		dst.num = next
		dst.kind = .Floating_Point if next == .Float else .Int
		dst.seen = true
	}
	return nil
}

@(private, require_results)
infer_merge_value :: proc(
	doc: ^tape.Document,
	at: tape.Node_Index,
	dst: ^Inferred_Field,
	fast_text_num: bool,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
	depth := 0,
) -> Write_Error {
	if depth > MAX_WRITE_DEPTH {
		return ops_write.Refused{at, .No_Spelling}
	}
	t := doc.nodes[at]
	#partial switch t.kind {
	case .Null:
		dst.nullable = true
		return nil
	case .True, .False:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .Bool, true
		} else if dst.kind != .Bool {
			return ops_write.Refused{at, .No_Spelling}
		}
		return nil
	case .Number:
		return infer_merge_number(doc, doc.src, at, t, fast_text_num, dst)
	case .String, .Plain:
		dk := infer_arrow_node_date_kind(doc, at)
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .Utf8, true
			dst.date_kind = dk
		} else if dst.kind != .Utf8 {
			return ops_write.Refused{at, .No_Spelling}
		} else if !dst.date_mixed && dst.date_kind != dk {
			dst.date_kind = .None
			dst.date_mixed = true
		}
		return nil
	case .Bytes:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .Binary, true
		} else if dst.kind != .Binary {
			return ops_write.Refused{at, .No_Spelling}
		}
		return nil
	case .Array:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .List, true
			if dst.elem == nil {
				ef, aerr := alloc_inferred_field("item", false, a)
				if aerr != nil { return aerr }
				dst.elem = ef
			}
		} else if dst.kind != .List {
			return ops_write.Refused{at, .No_Spelling}
		}
		r := tape.Reader{doc = doc}
		c, p, cerr := tape.children(r, at, a)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{at, .Partial} }
		defer tape.destroy_children(&c)
		for {
			_, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return ops_write.Refused{at, .Partial} }
			infer_merge_value(doc, val, dst.elem, fast_text_num, key_scratch, a, depth + 1) or_return
		}
		return nil
	case .Object:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .Struct, true
		} else if dst.kind != .Struct {
			return ops_write.Refused{at, .No_Spelling}
		}
		r := tape.Reader{doc = doc}
		c, p, cerr := tape.children(r, at, a)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{at, .Partial} }
		defer tape.destroy_children(&c)
		hint := 0
		for {
			key, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return ops_write.Refused{at, .Partial} }
			kname := read_key_into(doc, r, c, key, key_scratch) or_return
			child: ^Inferred_Field
			if hint < len(dst.children) && dst.children[hint].name == kname {
				child = dst.children[hint]
				hint += 1
			} else {
				for existing, j in dst.children {
					if existing.name == kname {
						child = existing
						hint = j + 1
						break
					}
				}
			}
			if child == nil {
				nf, aerr := alloc_inferred_field(kname, true, a)
				if aerr != nil { return aerr }
				if _, perr := append(&dst.children, nf); perr != nil {
					destroy_inferred_field(nf, a)
					return perr
				}
				child = nf
				hint = len(dst.children)
			}
			infer_merge_value(doc, val, child, fast_text_num, key_scratch, a, depth + 1) or_return
		}
		return nil
	}
	return ops_write.Refused{at, .No_Spelling}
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
	if .Held not_in doc.flags && tok.spelling & tape.SPELLING_DECODE == 0 && (tok.kind == .String || tok.kind == .Plain) {
		return string(doc.src[tok.lo:][:tok.n]), nil
	}
	text, st := tape.decode_text_into(doc, tok, scratch)
	if st == .Ok {
		return text, nil
	}
	if st == .Out_Of_Memory {
		return "", runtime.Allocator_Error.Out_Of_Memory
	}
	return "", ops_write.Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
}

@(private = "file")
sort_inferred_children :: proc(fields: []^Inferred_Field) {
	base_sort.by(fields, proc(a, b: ^Inferred_Field) -> bool {
		return a.name < b.name
	})
	for f in fields {
		for cur := f.elem; cur != nil; cur = cur.elem {
			if len(cur.children) > 0 {
				sort_inferred_children(cur.children[:])
			}
		}
		if len(f.children) > 0 {
			sort_inferred_children(f.children[:])
		}
	}
}

@(private, require_results)
materialize_inferred_field :: proc(inf: ^Inferred_Field, a: runtime.Allocator) -> (out: Field, err: runtime.Allocator_Error) {
	f: Field
	if len(inf.name) > 0 {
		cl, cerr := strings.clone(inf.name, a)
		if cerr != nil || len(cl) != len(inf.name) || raw_data(cl) == nil {
			delete(cl, a)
			return {}, cerr if cerr != nil else .Out_Of_Memory
		}
		f.name = cl
		f.name_owned = true
	}
	f.kind = inf.kind if inf.seen else .Null
	f.nullable = inf.nullable || f.kind == .Null
	switch inf.num {
	case .None:
	case .Int_Non_Neg, .Int_Signed:
		f.bit_width, f.is_signed = 64, true
	case .Uint:
		f.bit_width, f.is_signed = 64, false
	case .Float:
		f.precision = .Double
	}
	if f.kind == .Utf8 && !inf.date_mixed && inf.date_kind != .None {
		switch inf.date_kind {
		case .None:
		case .Local_Date:
			f.kind = .Date
			f.date_unit = .Day
		case .Local_Time:
			f.kind = .Time
			f.time_unit = .Microsecond
			f.bit_width = 64
		case .Local_Datetime:
			f.kind = .Timestamp
			f.time_unit = .Microsecond
		case .Datetime:
			f.kind = .Timestamp
			f.time_unit = .Microsecond
			tz, terr := strings.clone("UTC", a)
			if terr != nil || len(tz) != 3 || raw_data(tz) == nil {
				delete(tz, a)
				return {}, terr if terr != nil else .Out_Of_Memory
			}
			f.timezone = tz
		}
	}
	defer if err != nil {
		if f.name_owned { delete(f.name, a) }
		if len(f.timezone) > 0 { delete(f.timezone, a) }
		destroy_fields(f.children, a)
	}
	if f.kind == .List && inf.elem != nil {
		ch := alloc_slice(Field, 1, a) or_return
		f.children = ch
		f.children[0] = materialize_inferred_field(inf.elem, a) or_return
	} else if f.kind == .Struct && len(inf.children) > 0 {
		ch := alloc_slice(Field, len(inf.children), a) or_return
		f.children = ch
		for c, i in inf.children {
			f.children[i] = materialize_inferred_field(c, a) or_return
		}
	}
	return f, nil
}

// Infers/merges column types across general object rows into `cols` (shared by whole-table and streaming prescan).
@(private, require_results)
infer_object_rows :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	cols: ^[dynamic]^Inferred_Field,
	row_vals: ^[dynamic]tape.Node_Index,
	rows_seen: ^u64,
	allow_nested: bool,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error {
	fast_text_num := tape.has_fast_text_numbers(doc)
	// Gather the policy-selected value per column first (`.First`/`.Group` keep the
	// first duplicate, everything else last wins, mirroring `tape.member`) and infer
	// only that occurrence so a dropped duplicate never widens the written schema.
	dups_policy := tape.read_dups(doc.format, .Default) if doc.format != nil else .Last
	keep_first_dup := dups_policy == .First || dups_policy == .Group
	r := tape.Reader{doc = doc}
	for row_at in rows {
		if doc.nodes[row_at].kind != .Object {
			return ops_write.Refused{row_at, .Not_A_Table}
		}
		c, p, cherr := tape.children(r, row_at, a)
		if cherr != nil { return cherr }
		if p != .Found {
			tape.destroy_children(&c)
			return ops_write.Refused{row_at, .Partial}
		}
		if rerr := resize(row_vals, len(cols^)); rerr != nil {
			tape.destroy_children(&c)
			return rerr
		}
		for &v in row_vals^ { v = tape.NO_NODE }

		hint := 0
		for {
			key, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found {
				tape.destroy_children(&c)
				return ops_write.Refused{row_at, .Partial}
			}
			kname, kerr := read_key_into(doc, r, c, key, key_scratch)
			if kerr != nil {
				tape.destroy_children(&c)
				return kerr
			}
			ci := -1
			if hint < len(cols^) && cols[hint].name == kname {
				ci = hint
				hint += 1
			} else {
				for existing, j in cols^ {
					if existing.name == kname {
						ci = j
						hint = j + 1
						break
					}
				}
			}
			if ci < 0 {
				nf, aerr := alloc_inferred_field(kname, rows_seen^ > 0, a)
				if aerr != nil {
					tape.destroy_children(&c)
					return aerr
				}
				if _, perr := append(cols, nf); perr != nil {
					destroy_inferred_field(nf, a)
					tape.destroy_children(&c)
					return perr
				}
				if _, verr := append(row_vals, tape.NO_NODE); verr != nil {
					tape.destroy_children(&c)
					return verr
				}
				ci = len(cols^) - 1
				hint = len(cols^)
			}
			if !keep_first_dup || row_vals[ci] == tape.NO_NODE {
				row_vals[ci] = val
			}
		}
		tape.destroy_children(&c)
		for col, ci in cols^ {
			val := row_vals[ci]
			if val == tape.NO_NODE {
				col.nullable = true
				continue
			}
			if !allow_nested {
				vk := doc.nodes[val].kind
				if vk == .Array || vk == .Object {
					return ops_write.Refused{val, .No_Spelling}
				}
			}
			infer_merge_value(doc, val, col, fast_text_num, key_scratch, a) or_return
		}
		rows_seen^ += 1
	}
	return nil
}

@(private, require_results)
infer_table_schema :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	uniform_nrows: int,
	sort_keys: bool,
	tab_tbl: ^tape.Table,
	tab_keys: []tape.Node,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (schema: Schema, err: Write_Error) {
	schema.allocator = a
	fast_text_num := tape.has_fast_text_numbers(doc)

	cols, cerr := make([dynamic]^Inferred_Field, 0, len(tab_keys) if tab_tbl != nil else 16, a)
	if cerr != nil { return {}, cerr }
	defer {
		for c in cols {
			destroy_inferred_field(c, a)
		}
		delete(cols)
	}

	// Column-major fast path for uniform fixed-stride `Tabular_Ext` documents.
	if tab_tbl != nil && uniform_nrows > 0 {
		stride := tape.Node_Index(tab_tbl.width + 1)
		for htok, j in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, key_scratch)
			if st == .Out_Of_Memory {
				return {}, runtime.Allocator_Error.Out_Of_Memory
			}
			if st != .Ok {
				return {}, ops_write.Refused{0, .No_Spelling}
			}
			nf, aerr := alloc_inferred_field(hname, false, a)
			if aerr != nil { return {}, aerr }
			if _, perr := append(&cols, nf); perr != nil {
				destroy_inferred_field(nf, a)
				return {}, perr
			}
			infer_uniform_tabular_col(doc, tab_tbl.first_row + 1 + tape.Node_Index(j), stride, uniform_nrows, fast_text_num, nf, key_scratch, a) or_return
		}
	} else if tab_tbl != nil && len(rows) > 0 {
		ncols := len(tab_keys)
		for htok in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, key_scratch)
			if st == .Out_Of_Memory {
				return {}, runtime.Allocator_Error.Out_Of_Memory
			}
			if st != .Ok {
				return {}, ops_write.Refused{0, .No_Spelling}
			}
			nf, aerr := alloc_inferred_field(hname, false, a)
			if aerr != nil { return {}, aerr }
			if _, perr := append(&cols, nf); perr != nil {
				destroy_inferred_field(nf, a)
				return {}, perr
			}
		}

		nodes := raw_data(doc.nodes)
		src := doc.src
		cols_p := raw_data(cols)
		max_cells := 0
		for row_at in rows {
			rn := nodes[row_at]
			if rn.kind != .Object {
				return {}, ops_write.Refused{row_at, .Not_A_Table}
			}
			if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
				return {}, ops_write.Refused{row_at, .Partial}
			}
			cells := min(max(int(rn.n) - 1, 0), ncols)
			if cells > max_cells {
				max_cells = cells
			}
			for j in 0 ..< cells {
				cell_at := row_at + 1 + tape.Node_Index(j)
				t := nodes[cell_at]
				dst := cols_p[j]
				#partial switch t.kind {
				case .Null:
					dst.nullable = true
				case .True, .False:
					if !dst.seen || dst.kind == .Null {
						dst.kind, dst.seen = .Bool, true
					} else if dst.kind != .Bool {
						return {}, ops_write.Refused{cell_at, .No_Spelling}
					}
				case .Number:
					infer_merge_number(doc, src, cell_at, t, fast_text_num, dst) or_return
				case .String, .Plain:
					dk := infer_arrow_node_date_kind(doc, cell_at)
					if !dst.seen || dst.kind == .Null {
						dst.kind, dst.seen = .Utf8, true
						dst.date_kind = dk
					} else if dst.kind != .Utf8 {
						return {}, ops_write.Refused{cell_at, .No_Spelling}
					} else if !dst.date_mixed && dst.date_kind != dk {
						dst.date_kind = .None
						dst.date_mixed = true
					}
				case .Bytes:
					if !dst.seen || dst.kind == .Null {
						dst.kind, dst.seen = .Binary, true
					} else if dst.kind != .Binary {
						return {}, ops_write.Refused{cell_at, .No_Spelling}
					}
				case:
					infer_merge_value(doc, cell_at, dst, fast_text_num, key_scratch, a) or_return
				}
			}
			for j in cells ..< ncols {
				cols_p[j].nullable = true
			}
		}
		if max_cells < ncols {
			for j in max_cells ..< ncols {
				destroy_inferred_field(cols[j], a)
			}
			resize(&cols, max_cells)
		}
	} else {
		row_vals := make([dynamic]tape.Node_Index, a)
		defer delete(row_vals)
		rows_seen := u64(0)
		infer_object_rows(doc, rows, &cols, &row_vals, &rows_seen, true, key_scratch, a) or_return
	}

	if sort_keys && len(cols) > 0 {
		sort_inferred_children(cols[:])
	}

	res := Schema{allocator = a}
	fields, ferr := alloc_slice(Field, len(cols), a)
	if ferr != nil { return {}, ferr }
	res.fields = fields
	ok_ret := false
	defer if !ok_ret {
		destroy_schema(&res)
	}
	for c, i in cols {
		mf, merr := materialize_inferred_field(c, a)
		if merr != nil { return {}, merr }
		if mf.kind == .List || mf.kind == .Struct {
			res.has_nested = true
		}
		res.fields[i] = mf
	}
	ok_ret = true
	return res, nil
}
