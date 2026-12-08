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

@(private = "file")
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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
	fast_text_num := .Held not_in doc.flags && is_standard_decimal_format(doc.format)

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
		seen_in_row := make([dynamic]bool, a)
		defer delete(seen_in_row)

		r := tape.Reader{doc = doc}
		for row_at, ri in rows {
			if doc.nodes[row_at].kind != .Object {
				return {}, ops_write.Refused{row_at, .Not_A_Table}
			}
			c, p, cherr := tape.children(r, row_at, a)
			if cherr != nil { return {}, cherr }
			if p != .Found { return {}, ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&c)

			prev_cols := len(cols)
			if prev_cols > cap(seen_in_row) {
				if rerr := reserve(&seen_in_row, max(cap(seen_in_row) * 2, prev_cols, 16)); rerr != nil {
					return {}, rerr
				}
			}
			if rerr := resize(&seen_in_row, prev_cols); rerr != nil {
				return {}, rerr
			}
			for j in 0 ..< prev_cols {
				seen_in_row[j] = false
			}

			hint := 0
			for {
				key, val, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return {}, ops_write.Refused{row_at, .Partial} }
				kname := read_key_into(doc, r, c, key, key_scratch) or_return
				ci := -1
				if hint < len(cols) && cols[hint].name == kname {
					ci = hint
					hint += 1
				} else {
					for existing, j in cols {
						if existing.name == kname {
							ci = j
							hint = j + 1
							break
						}
					}
				}
				if ci < 0 {
					nf, aerr := alloc_inferred_field(kname, ri > 0, a)
					if aerr != nil { return {}, aerr }
					if _, perr := append(&cols, nf); perr != nil {
						destroy_inferred_field(nf, a)
						return {}, perr
					}
					ci = len(cols) - 1
					hint = len(cols)
				} else if ci < prev_cols {
					seen_in_row[ci] = true
				}
				infer_merge_value(doc, val, cols[ci], fast_text_num, key_scratch, a) or_return
			}
			for j in 0 ..< prev_cols {
				if !seen_in_row[j] {
					cols[j].nullable = true
				}
			}
		}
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
