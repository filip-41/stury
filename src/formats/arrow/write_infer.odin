package arrow

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Document -> Apache Arrow `Schema` inference for flat (`Tabular_Ext`) and nested `tape.Document`s.

@(private)
Inferred_Field :: struct {
	name:        string,
	kind:        Type_Kind,
	bit_width:   i32,
	is_signed:   bool,
	has_neg_int: bool,
	precision:   Float_Precision,
	nullable:    bool,
	seen:        bool,
	// For List (1 elem) or Struct (named subfields):
	elem:        ^Inferred_Field,
	children:    [dynamic]^Inferred_Field,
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

// Fast classification of short unheld ASCII decimal numbers (`1..18` bytes) during schema inference,
// avoiding full float/int parsing when only `.Int`/`.Float` and sign matter.
@(private, require_results)
classify_short_text_number :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> (kind: spell.Number_Kind, is_neg: bool, ok: bool) #no_bounds_check {
	sp := t.spelling
	if sp & (tape.NUMBER_KIND | tape.SPELLING_DECODE) != 0 {
		return {}, false, false
	}
	if sp & (tape.NUMBER_EXP | tape.NUMBER_POINT) == 0 {
		idig, fdig := tape.number_digits(sp)
		if idig > 0 && idig < 31 && fdig < 31 {
			if fdig == 0 && idig <= 18 {
				neg := int(t.n) > idig && (t.n != 2 || src[t.lo + 1] != '0')
				return .Int, neg, true
			}
			if fdig > 0 && idig + fdig <= 18 {
				return .Float, false, true
			}
		}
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
	if first - '0' > 9 {
		return {}, false, false
	}
	i += 1
	if first == '0' {
		if i == n {
			// `"0"` or `"-0"` -> Int, non-negative (`i64(0) < 0` is false).
			return .Int, false, true
		}
		if b[i] != '.' {
			return {}, false, false
		}
	}
	has_dot := false
	for ; i < n; i += 1 {
		c := b[i]
		if c - '0' <= 9 {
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
	at: tape.Node_Index,
	nk: spell.Number_Kind,
	is_neg: bool,
	dst: ^Inferred_Field,
) -> Write_Error {
	switch nk {
	case .Int:
		if is_neg {
			dst.has_neg_int = true
		}
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.bit_width, dst.is_signed, dst.seen = .Int, 64, true, true
		} else if dst.kind == .Int && !dst.is_signed {
			if is_neg {
				dst.kind, dst.precision = .Floating_Point, .Double
			}
		} else if dst.kind != .Int && dst.kind != .Floating_Point {
			return ops_write.Refused{at, .No_Spelling}
		}
	case .Uint:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.bit_width, dst.is_signed, dst.seen = .Int, 64, false, true
		} else if dst.kind == .Int && dst.is_signed {
			if !dst.has_neg_int {
				dst.is_signed = false
			} else {
				dst.kind, dst.precision = .Floating_Point, .Double
			}
		} else if dst.kind != .Int && dst.kind != .Floating_Point {
			return ops_write.Refused{at, .No_Spelling}
		}
	case .Float:
		if !dst.seen || dst.kind == .Null || dst.kind == .Int {
			dst.kind, dst.precision, dst.seen = .Floating_Point, .Double, true
		} else if dst.kind != .Floating_Point {
			return ops_write.Refused{at, .No_Spelling}
		}
	case .Wide:
		return ops_write.Refused{at, .No_Spelling}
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
		if fast_text_num {
			if nk, is_neg, ok := classify_short_text_number(doc.src, t); ok {
				return infer_merge_number_kind(at, nk, is_neg, dst)
			}
		}
		num, ok := tape.node_number(doc, at)
		if !ok {
			return ops_write.Refused{at, .No_Spelling}
		}
		return infer_merge_number_kind(at, num.kind, num.kind == .Int && i64(num.bits) < 0, dst)
	case .String, .Plain:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .Utf8, true
		} else if dst.kind != .Utf8 {
			return ops_write.Refused{at, .No_Spelling}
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
	slice.sort_by(fields, proc(a, b: ^Inferred_Field) -> bool {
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
	f.bit_width = inf.bit_width
	f.is_signed = inf.is_signed
	f.precision = inf.precision
	defer if err != nil {
		if f.name_owned { delete(f.name, a) }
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
	fast_text_num := .Held not_in doc.flags && tape.is_standard_decimal_format(doc.format)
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
	fast_text_num := .Held not_in doc.flags && tape.is_standard_decimal_format(doc.format)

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
					if fast_text_num {
						if nk, is_neg, ok := classify_short_text_number(src, t); ok {
							infer_merge_number_kind(cell_at, nk, is_neg, dst) or_return
							continue
						}
					}
					num, ok := tape.node_number(doc, cell_at)
					if !ok {
						return {}, ops_write.Refused{cell_at, .No_Spelling}
					}
					infer_merge_number_kind(cell_at, num.kind, num.kind == .Int && i64(num.bits) < 0, dst) or_return
				case .String, .Plain:
					if !dst.seen || dst.kind == .Null {
						dst.kind, dst.seen = .Utf8, true
					} else if dst.kind != .Utf8 {
						return {}, ops_write.Refused{cell_at, .No_Spelling}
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
