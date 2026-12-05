package arrow

import "base:intrinsics"
import "base:runtime"
import "core:compress/lz4"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Apache Arrow IPC File & Stream writer from any `tape.Document`.

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error

// Columnar-specific tuning options for Arrow IPC writing.
Encode_Options :: struct {
	batch_rows:  int, // rows per RecordBatch (0 = default 65,536)
	compression: Compression_Codec, // .None or .LZ4_Frame
	schema:      ^Schema, // optional explicit schema (nil = infer from document)
}

DEFAULT_BATCH_ROWS :: 65_536
MAX_WRITE_DEPTH :: 128

// Writes `doc` (an array of row objects or a single row object) as Apache Arrow IPC File or Stream.
@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.File,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	if spec > max(Spec) {
		return nil, {}, tape.Bad_Option{"spec"}
	}
	if enc.compression > max(Compression_Codec) || enc.compression == .Zstd {
		return nil, {}, tape.Bad_Option{"compression"}
	}
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, {}, 4096); serr != nil {
		return nil, {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, spec, opts, enc, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return nil, {}, err
	}
	text, err = ops_write.out_finish(&out)
	if err != nil {
		dropped = {}
	}
	return text, dropped, err
}

// Writes `doc` as Arrow IPC File or Stream directly to an `io.Writer` sink.
@(require_results)
write_to :: proc(
	sink: io.Writer,
	doc: ^tape.Document,
	spec := Spec.File,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	if enc.compression > max(Compression_Codec) || enc.compression == .Zstd {
		return {}, tape.Bad_Option{"compression"}
	}
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, sink, 0); serr != nil {
		return {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, spec, opts, enc, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return {}, err
	}
	_, err = ops_write.out_finish(&out)
	if err != nil {
		dropped = {}
	}
	return dropped, err
}

// ============================================================================
// Document -> Arrow Schema inference
// ============================================================================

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

@(private, require_results)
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
				ef, aerr := new(Inferred_Field, a)
				if aerr != nil { return aerr }
				ename, enerr := strings.clone("item", a)
				if enerr != nil {
					free(ef, a)
					return enerr
				}
				ef.name = ename
				ef.kind = .Null
				ef.children.allocator = a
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
				nf, aerr := new(Inferred_Field, a)
				if aerr != nil { return aerr }
				nname, nnerr := strings.clone(kname, a)
				if nnerr != nil {
					free(nf, a)
					return nnerr
				}
				nf.name = nname
				nf.kind = .Null
				nf.nullable = true
				nf.children.allocator = a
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
	text, st := tape.decode_text_into(doc, tok, scratch)
	if st == .Ok {
		return text, nil
	}
	if st == .Out_Of_Memory {
		return "", runtime.Allocator_Error.Out_Of_Memory
	}
	return "", ops_write.Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
}

@(private)
sort_inferred_field :: proc(f: ^Inferred_Field) {
	if f.elem != nil {
		sort_inferred_field(f.elem)
	}
	if len(f.children) > 0 {
		sort_inferred_children(f.children[:])
	}
}

@(private)
sort_inferred_children :: proc(fields: []^Inferred_Field) {
	slice.sort_by(fields, proc(a, b: ^Inferred_Field) -> bool {
		return a.name < b.name
	})
	for f in fields {
		sort_inferred_field(f)
	}
}

@(private, require_results)
materialize_inferred_field :: proc(inf: ^Inferred_Field, a: runtime.Allocator) -> (out: Field, err: runtime.Allocator_Error) {
	f: Field
	f.name = strings.clone(inf.name, a) or_return
	f.name_owned = len(f.name) > 0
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
		ch := make([]Field, 1, a) or_return
		f.children = ch
		f.children[0] = materialize_inferred_field(inf.elem, a) or_return
	} else if f.kind == .Struct && len(inf.children) > 0 {
		ch := make([]Field, len(inf.children), a) or_return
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
	sort_keys: bool,
	tab_tbl: ^tape.Table,
	tab_keys: []tape.Node,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (schema: Schema, err: Write_Error) {
	schema.allocator = a
	fast_text_num := .Held not_in doc.flags && is_standard_decimal_format(doc.format)

	cols := make([dynamic]^Inferred_Field, 0, len(tab_keys) if tab_tbl != nil else 16, a)
	defer {
		for c in cols {
			destroy_inferred_field(c, a)
		}
		delete(cols)
	}

	// Fast path for flat `Tabular_Ext` documents with unique header keys:
	// read headers once and scan cells directly by positional offset without per-row key lookup.
	if tab_tbl != nil && len(rows) > 0 {
		ncols := len(tab_keys)
		for htok in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, key_scratch)
			if st == .Out_Of_Memory {
				return {}, runtime.Allocator_Error.Out_Of_Memory
			}
			if st != .Ok {
				return {}, ops_write.Refused{0, .No_Spelling}
			}
			nf, aerr := new(Inferred_Field, a)
			if aerr != nil { return {}, aerr }
			nname, nnerr := strings.clone(hname, a)
			if nnerr != nil {
				free(nf, a)
				return {}, nnerr
			}
			nf.name = nname
			nf.kind = .Null
			nf.children.allocator = a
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
			c, p, cerr := tape.children(r, row_at, a)
			if cerr != nil { return {}, cerr }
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
					nf, aerr := new(Inferred_Field, a)
					if aerr != nil { return {}, aerr }
					nname, nnerr := strings.clone(kname, a)
					if nnerr != nil {
						free(nf, a)
						return {}, nnerr
					}
					nf.name = nname
					nf.kind = .Null
					nf.nullable = ri > 0 // absent in earlier rows
					nf.children.allocator = a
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
	fields, ferr := make([]Field, len(cols), a)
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

// ============================================================================
// Column Builders & RecordBatch Encoding
// ============================================================================

@(private)
Col_Builder :: struct {
	field:      ^Field,
	length:     i64,
	null_count: i64,
	row_hint:   int,
	validity:   [dynamic]u8,
	values:     [dynamic]u8, // fixed-width data, bit-packed bools, or 32-bit offsets
	data:       [dynamic]u8, // UTF-8 / Binary payload bytes
	children:   []Col_Builder,
}

@(private)
init_col_builder :: proc(cb: ^Col_Builder, f: ^Field, row_hint: int, a: runtime.Allocator) -> runtime.Allocator_Error {
	cb^ = {field = f, row_hint = row_hint}
	cb.validity.allocator = a
	cb.values.allocator = a
	cb.data.allocator = a
	if row_hint > 0 {
		#partial switch f.kind {
		case .Bool:
			reserve(&cb.values, (row_hint + 7) >> 3) or_return
		case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
			w := fixed_byte_width(f)
			if w > 0 {
				reserve(&cb.values, row_hint * w) or_return
			}
		case .Utf8, .Binary:
			reserve(&cb.values, (row_hint + 1) * 4) or_return
			reserve(&cb.data, row_hint * 8) or_return
		case .List:
			reserve(&cb.values, (row_hint + 1) * 4) or_return
		}
	}
	if f.kind == .Utf8 || f.kind == .Binary || f.kind == .List {
		// Arrow offsets start with leading 0 (`i32le`).
		z := [4]u8{}
		append(&cb.values, ..z[:]) or_return
	}
	if len(f.children) > 0 {
		ch := make([]Col_Builder, len(f.children), a) or_return
		cb.children = ch
		for &cf, i in f.children {
			if err := init_col_builder(&cb.children[i], &cf, row_hint, a); err != nil {
				destroy_col_builder(cb, a)
				return err
			}
		}
	}
	return nil
}

@(private)
reset_col_builder :: proc(cb: ^Col_Builder) -> runtime.Allocator_Error {
	cb.length = 0
	cb.null_count = 0
	clear(&cb.validity)
	clear(&cb.values)
	clear(&cb.data)
	if cb.field.kind == .Utf8 || cb.field.kind == .Binary || cb.field.kind == .List {
		z := [4]u8{}
		append(&cb.values, ..z[:]) or_return
	}
	for &c in cb.children {
		reset_col_builder(&c) or_return
	}
	return nil
}

@(private)
destroy_col_builder :: proc(cb: ^Col_Builder, a: runtime.Allocator) {
	delete(cb.validity)
	delete(cb.values)
	delete(cb.data)
	for &c in cb.children {
		destroy_col_builder(&c, a)
	}
	delete(cb.children, a)
	cb^ = {}
}

// Geometrically grows `buf` so bit `idx` fits, zero-filling any newly exposed bytes, and sets bit `idx` when `val` is true.
@(private)
set_bitmap_bit :: #force_inline proc(buf: ^[dynamic]u8, idx: int, val: bool, row_hint := 0) -> runtime.Allocator_Error #no_bounds_check {
	byte_idx := idx >> 3
	if byte_idx >= len(buf^) {
		grow_bitmap_bytes(buf, byte_idx + 1, row_hint) or_return
	}
	if val {
		buf[byte_idx] |= u8(1) << uint(idx & 7)
	}
	return nil
}

@(private = "file")
grow_bitmap_bytes :: proc(buf: ^[dynamic]u8, need: int, row_hint: int) -> runtime.Allocator_Error {
	old := len(buf^)
	if need > cap(buf^) {
		hint_bytes := (row_hint + 7) >> 3
		new_cap := max(cap(buf^) * 2, need, hint_bytes, 64)
		reserve(buf, new_cap) or_return
	}
	non_zero_resize(buf, need) or_return
	if need > old {
		runtime.mem_zero(&buf[old], need - old)
	}
	return nil
}

// Lazily initializes `cb.validity` on the first null at `idx` (marking `0 ..< idx` valid and `idx` null),
// or ensures byte `idx >> 3` exists (zeroed) for subsequent nulls.
@(private)
validity_mark_null :: proc(cb: ^Col_Builder, idx: int) -> runtime.Allocator_Error {
	byte_idx := idx >> 3
	need := byte_idx + 1
	if len(cb.validity) == 0 {
		hint_bytes := (cb.row_hint + 7) >> 3
		if need > cap(cb.validity) {
			reserve(&cb.validity, max(cap(cb.validity) * 2, need, hint_bytes, 64)) or_return
		}
		non_zero_resize(&cb.validity, need) or_return
		for k in 0 ..< byte_idx {
			cb.validity[k] = 0xFF
		}
		cb.validity[byte_idx] = u8((u32(1) << uint(idx & 7)) - 1)
		return nil
	}
	return set_bitmap_bit(&cb.validity, idx, false, cb.row_hint)
}

@(private)
append_i32_le :: #force_inline proc(buf: ^[dynamic]u8, v: i32) -> runtime.Allocator_Error {
	raw: [4]u8 = ---
	intrinsics.unaligned_store((^i32le)(&raw[0]), i32le(v))
	_, err := append(buf, ..raw[:])
	return err
}

@(private, require_results)
col_append_null :: proc(cb: ^Col_Builder) -> runtime.Allocator_Error {
	idx := int(cb.length)
	cb.length += 1
	cb.null_count += 1
	if cb.field.kind != .Null {
		validity_mark_null(cb, idx) or_return
	}
	#partial switch cb.field.kind {
	case .Null:
	case .Bool:
		set_bitmap_bit(&cb.values, idx, false, cb.row_hint) or_return
	case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
		w := fixed_byte_width(cb.field)
		zeros: [16]u8
		for rem := w; rem > 0; {
			step := min(rem, len(zeros))
			append(&cb.values, ..zeros[:step]) or_return
			rem -= step
		}
	case .Utf8, .Binary:
		append_i32_le(&cb.values, i32(len(cb.data))) or_return
	case .List:
		child_len := i32(cb.children[0].length) if len(cb.children) > 0 else 0
		append_i32_le(&cb.values, child_len) or_return
	case .Struct:
		for &ch in cb.children {
			col_append_null(&ch) or_return
		}
	}
	return nil
}

@(private, require_results)
validate_write_fields :: proc(fields: []Field, depth: int) -> bool {
	if depth > MAX_WRITE_DEPTH { return false }
	for &f in fields {
		#partial switch f.kind {
		case .Null, .Bool, .Utf8, .Binary:
			if len(f.children) != 0 { return false }
		case .Int:
			if len(f.children) != 0 || (f.bit_width != 8 && f.bit_width != 16 && f.bit_width != 32 && f.bit_width != 64) {
				return false
			}
		case .Floating_Point:
			if len(f.children) != 0 || f.precision < .Half || f.precision > .Double { return false }
		case .Fixed_Size_Bin:
			if len(f.children) != 0 || f.bit_width < 0 { return false }
		case .List:
			if len(f.children) != 1 || !validate_write_fields(f.children, depth + 1) { return false }
		case .Struct:
			if !validate_write_fields(f.children, depth + 1) { return false }
		case:
			return false
		}
	}
	return true
}

@(private, require_results)
col_append_node :: proc(
	cb: ^Col_Builder,
	doc: ^tape.Document,
	at: tape.Node_Index,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
	depth := 0,
) -> Write_Error {
	if depth > MAX_WRITE_DEPTH {
		return ops_write.Refused{at, .No_Spelling}
	}
	if at == tape.NO_NODE || doc.nodes[at].kind == .Null {
		if !cb.field.nullable {
			return ops_write.Refused{at if at != tape.NO_NODE else 0, .No_Spelling}
		}
		col_append_null(cb) or_return
		return nil
	}
	if cb.field.kind == .Null {
		return ops_write.Refused{at, .No_Spelling}
	}
	t := doc.nodes[at]
	idx := int(cb.length)
	cb.length += 1
	if cb.null_count > 0 {
		set_bitmap_bit(&cb.validity, idx, true, cb.row_hint) or_return
	}
	#partial switch cb.field.kind {
	case .Bool:
		if t.kind != .True && t.kind != .False {
			return ops_write.Refused{at, .No_Spelling}
		}
		set_bitmap_bit(&cb.values, idx, t.kind == .True, cb.row_hint) or_return
	case .Int:
		if t.kind != .Number {
			return ops_write.Refused{at, .No_Spelling}
		}
		num, ok := tape.node_number(doc, at)
		if !ok { return ops_write.Refused{at, .No_Spelling} }
		raw: [8]u8 = ---
		w := fixed_byte_width(cb.field)
		if cb.field.is_signed {
			if num.kind != .Int {
				return ops_write.Refused{at, .No_Spelling}
			}
			v := i64(num.bits)
			switch w {
			case 1:
				if v < i64(min(i8)) || v > i64(max(i8)) { return ops_write.Refused{at, .No_Spelling} }
				raw[0] = u8(i8(v))
			case 2:
				if v < i64(min(i16)) || v > i64(max(i16)) { return ops_write.Refused{at, .No_Spelling} }
				intrinsics.unaligned_store((^i16le)(&raw[0]), i16le(v))
			case 4:
				if v < i64(min(i32)) || v > i64(max(i32)) { return ops_write.Refused{at, .No_Spelling} }
				intrinsics.unaligned_store((^i32le)(&raw[0]), i32le(v))
			case 8:
				intrinsics.unaligned_store((^i64le)(&raw[0]), i64le(v))
			case:
				return ops_write.Refused{at, .No_Spelling}
			}
		} else {
			u: u64
			#partial switch num.kind {
			case .Int:
				if i64(num.bits) < 0 { return ops_write.Refused{at, .No_Spelling} }
				u = num.bits
			case .Uint:
				u = num.bits
			case:
				return ops_write.Refused{at, .No_Spelling}
			}
			switch w {
			case 1:
				if u > u64(max(u8)) { return ops_write.Refused{at, .No_Spelling} }
				raw[0] = u8(u)
			case 2:
				if u > u64(max(u16)) { return ops_write.Refused{at, .No_Spelling} }
				intrinsics.unaligned_store((^u16le)(&raw[0]), u16le(u))
			case 4:
				if u > u64(max(u32)) { return ops_write.Refused{at, .No_Spelling} }
				intrinsics.unaligned_store((^u32le)(&raw[0]), u32le(u))
			case 8:
				intrinsics.unaligned_store((^u64le)(&raw[0]), u64le(u))
			case:
				return ops_write.Refused{at, .No_Spelling}
			}
		}
		append(&cb.values, ..raw[:w]) or_return
	case .Floating_Point:
		if t.kind != .Number {
			return ops_write.Refused{at, .No_Spelling}
		}
		num, ok := tape.node_number(doc, at)
		if !ok { return ops_write.Refused{at, .No_Spelling} }
		fv: f64
		switch num.kind {
		case .Int:   fv = f64(i64(num.bits))
		case .Uint:  fv = f64(num.bits)
		case .Float: fv = transmute(f64)num.bits
		case .Wide:  return ops_write.Refused{at, .No_Spelling}
		}
		raw: [8]u8 = ---
		switch cb.field.precision {
		case .Half:
			h := f16(fv)
			intrinsics.unaligned_store((^u16le)(&raw[0]), u16le(transmute(u16)h))
			append(&cb.values, ..raw[:2]) or_return
		case .Single:
			s := f32(fv)
			intrinsics.unaligned_store((^u32le)(&raw[0]), u32le(transmute(u32)s))
			append(&cb.values, ..raw[:4]) or_return
		case .Double:
			intrinsics.unaligned_store((^u64le)(&raw[0]), u64le(transmute(u64)fv))
			append(&cb.values, ..raw[:8]) or_return
		}
	case .Fixed_Size_Bin:
		if t.kind != .Bytes && t.kind != .String && t.kind != .Plain {
			return ops_write.Refused{at, .No_Spelling}
		}
		w := fixed_byte_width(cb.field)
		s, st := tape.decode_text_into(doc, at, text_scratch)
		if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
		if st != .Ok || len(s) != w { return ops_write.Refused{at, .No_Spelling} }
		append(&cb.values, ..transmute([]u8)s) or_return
	case .Utf8, .Binary:
		if cb.field.kind == .Utf8 {
			if t.kind != .String && t.kind != .Plain {
				return ops_write.Refused{at, .No_Spelling}
			}
		} else {
			if t.kind != .Bytes && t.kind != .String && t.kind != .Plain {
				return ops_write.Refused{at, .No_Spelling}
			}
		}
		s, st := tape.decode_text_into(doc, at, text_scratch)
		if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
		if st != .Ok || u64(len(cb.data)) + u64(len(s)) > u64(max(i32)) {
			return ops_write.Refused{at, .No_Spelling}
		}
		append(&cb.data, ..transmute([]u8)s) or_return
		append_i32_le(&cb.values, i32(len(cb.data))) or_return
	case .List:
		if t.kind != .Array || len(cb.children) != 1 {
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
			col_append_node(&cb.children[0], doc, val, text_scratch, a, depth + 1) or_return
		}
		if cb.children[0].length > i64(max(i32)) {
			return ops_write.Refused{at, .No_Spelling}
		}
		append_i32_le(&cb.values, i32(cb.children[0].length)) or_return
	case .Struct:
		if t.kind != .Object {
			return ops_write.Refused{at, .No_Spelling}
		}
		r := tape.Reader{doc = doc}
		nch := len(cb.children)
		if nch <= 16 {
			svals: [16]tape.Node_Index = ---
			for j in 0 ..< nch {
				svals[j] = tape.NO_NODE
			}
			c, p, cerr := tape.children(r, at, a)
			if cerr != nil { return cerr }
			if p == .Found {
				defer tape.destroy_children(&c)
				hint := 0
				for {
					key, val, cp := tape.next_child(r, &c)
					if cp == .Missing { break }
					if cp != .Found { return ops_write.Refused{at, .Partial} }
					kname := read_key_into(doc, r, c, key, text_scratch) or_return
					if hint < nch && cb.children[hint].field.name == kname {
						svals[hint] = val
						hint += 1
					} else {
						for &ch, j in cb.children {
							if ch.field.name == kname {
								svals[j] = val
								hint = j + 1
								break
							}
						}
					}
				}
				for &ch, j in cb.children {
					if svals[j] != tape.NO_NODE {
						col_append_node(&ch, doc, svals[j], text_scratch, a, depth + 1) or_return
					} else {
						col_append_null(&ch) or_return
					}
				}
				return nil
			}
		}
		for &ch in cb.children {
			val, p := tape.member(r, at, ch.field.name)
			if p == .Found {
				col_append_node(&ch, doc, val, text_scratch, a, depth + 1) or_return
			} else {
				col_append_null(&ch) or_return
			}
		}
	case:
		return ops_write.Refused{at, .No_Spelling}
	}
	return nil
}

// Column-major encoder for a contiguous uniform tabular batch (`row_at[k] = first_row + k * stride`).
@(private = "file", require_results)
append_tabular_column :: proc(
	cb: ^Col_Builder,
	doc: ^tape.Document,
	first_cell: tape.Node_Index,
	stride: tape.Node_Index,
	batch_rows: int,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error #no_bounds_check {
	if batch_rows == 0 {
		return nil
	}
	nodes := raw_data(doc.nodes)
	src := doc.src
	not_held := .Held not_in doc.flags
	strict_num := not_held && doc.format.number == tape.number_strict

	#partial switch cb.field.kind {
	case .Int:
		if cb.field.bit_width == 64 {
			non_zero_resize(&cb.values, batch_rows * 8) or_return
			if cb.field.is_signed {
				dst := ([^]i64le)(raw_data(cb.values))
				at := first_cell
				for k in 0 ..< batch_rows {
					t := nodes[at]
					if t.kind == .Null {
						if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
						cb.null_count += 1
						validity_mark_null(cb, k) or_return
						dst[k] = 0
					} else {
						if t.kind != .Number { return ops_write.Refused{at, .No_Spelling} }
						num: spell.Number
						if strict_num {
							nok: bool
							num, nok = spell.number_strict(src, t.lo, t.lo + u64(t.n))
							if !nok { return ops_write.Refused{at, .No_Spelling} }
						} else {
							nok: bool
							num, nok = tape.node_number(doc, at)
							if !nok { return ops_write.Refused{at, .No_Spelling} }
						}
						if num.kind != .Int { return ops_write.Refused{at, .No_Spelling} }
						if cb.null_count > 0 {
							set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
						}
						dst[k] = i64le(i64(num.bits))
					}
					at += stride
				}
			} else {
				dst := ([^]u64le)(raw_data(cb.values))
				at := first_cell
				for k in 0 ..< batch_rows {
					t := nodes[at]
					if t.kind == .Null {
						if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
						cb.null_count += 1
						validity_mark_null(cb, k) or_return
						dst[k] = 0
					} else {
						if t.kind != .Number { return ops_write.Refused{at, .No_Spelling} }
						num: spell.Number
						if strict_num {
							nok: bool
							num, nok = spell.number_strict(src, t.lo, t.lo + u64(t.n))
							if !nok { return ops_write.Refused{at, .No_Spelling} }
						} else {
							nok: bool
							num, nok = tape.node_number(doc, at)
							if !nok { return ops_write.Refused{at, .No_Spelling} }
						}
						u: u64
						#partial switch num.kind {
						case .Int:
							if i64(num.bits) < 0 { return ops_write.Refused{at, .No_Spelling} }
							u = num.bits
						case .Uint:
							u = num.bits
						case:
							return ops_write.Refused{at, .No_Spelling}
						}
						if cb.null_count > 0 {
							set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
						}
						dst[k] = u64le(u)
					}
					at += stride
				}
			}
			cb.length = i64(batch_rows)
			return nil
		}

	case .Floating_Point:
		if cb.field.precision == .Double {
			non_zero_resize(&cb.values, batch_rows * 8) or_return
			dst := ([^]u64le)(raw_data(cb.values))
			at := first_cell
			for k in 0 ..< batch_rows {
				t := nodes[at]
				if t.kind == .Null {
					if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
					cb.null_count += 1
					validity_mark_null(cb, k) or_return
					dst[k] = 0
				} else {
					if t.kind != .Number { return ops_write.Refused{at, .No_Spelling} }
					num: spell.Number
					if strict_num {
						nok: bool
						num, nok = spell.number_strict(src, t.lo, t.lo + u64(t.n))
						if !nok { return ops_write.Refused{at, .No_Spelling} }
					} else {
						nok: bool
						num, nok = tape.node_number(doc, at)
						if !nok { return ops_write.Refused{at, .No_Spelling} }
					}
					bits: u64
					switch num.kind {
					case .Int:   bits = transmute(u64)f64(i64(num.bits))
					case .Uint:  bits = transmute(u64)f64(num.bits)
					case .Float: bits = num.bits
					case .Wide:  return ops_write.Refused{at, .No_Spelling}
					}
					if cb.null_count > 0 {
						set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
					}
					dst[k] = u64le(bits)
				}
				at += stride
			}
			cb.length = i64(batch_rows)
			return nil
		}

	case .Bool:
		nbytes := (batch_rows + 7) >> 3
		resize(&cb.values, nbytes) or_return
		runtime.mem_zero(raw_data(cb.values), nbytes)
		vals_p := raw_data(cb.values)
		at := first_cell
		for k in 0 ..< batch_rows {
			t := nodes[at]
			if t.kind == .Null {
				if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
				cb.null_count += 1
				validity_mark_null(cb, k) or_return
			} else {
				if t.kind != .True && t.kind != .False { return ops_write.Refused{at, .No_Spelling} }
				if cb.null_count > 0 {
					set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
				}
				if t.kind == .True {
					vals_p[k >> 3] |= u8(1) << uint(k & 7)
				}
			}
			at += stride
		}
		cb.length = i64(batch_rows)
		return nil

	case .Utf8, .Binary:
		is_utf8 := cb.field.kind == .Utf8
		non_zero_resize(&cb.values, (batch_rows + 1) * 4) or_return
		offs := ([^]i32le)(raw_data(cb.values))
		offs[0] = 0
		at := first_cell
		for k in 0 ..< batch_rows {
			t := nodes[at]
			if t.kind == .Null {
				if !cb.field.nullable { return ops_write.Refused{at, .No_Spelling} }
				cb.null_count += 1
				validity_mark_null(cb, k) or_return
				offs[k + 1] = i32le(len(cb.data))
			} else {
				if is_utf8 {
					if t.kind != .String && t.kind != .Plain { return ops_write.Refused{at, .No_Spelling} }
				} else {
					if t.kind != .Bytes && t.kind != .String && t.kind != .Plain { return ops_write.Refused{at, .No_Spelling} }
				}
				if cb.null_count > 0 {
					set_bitmap_bit(&cb.validity, k, true, batch_rows) or_return
				}
				if not_held && t.spelling & tape.SPELLING_DECODE == 0 {
					n := int(t.n)
					cur_len := len(cb.data)
					if u64(cur_len) + u64(n) > u64(max(i32)) {
						return ops_write.Refused{at, .No_Spelling}
					}
					if n > 0 {
						append(&cb.data, ..src[t.lo:][:n]) or_return
					}
				} else {
					s, st := tape.decode_text_into(doc, at, text_scratch)
					if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
					if st != .Ok || u64(len(cb.data)) + u64(len(s)) > u64(max(i32)) {
						return ops_write.Refused{at, .No_Spelling}
					}
					if len(s) > 0 {
						append(&cb.data, ..transmute([]u8)s) or_return
					}
				}
				offs[k + 1] = i32le(len(cb.data))
			}
			at += stride
		}
		cb.length = i64(batch_rows)
		return nil
	}

	at := first_cell
	for _ in 0 ..< batch_rows {
		col_append_node(cb, doc, at, text_scratch, a) or_return
		at += stride
	}
	return nil
}

@(private = "file")
estimate_builder_body_bytes :: proc(cb: ^Col_Builder) -> int {
	pad8 :: #force_inline proc "contextless" (n: int) -> int {
		return (n + 7) & ~int(7)
	}
	total := 0
	val_len := len(cb.validity) if cb.null_count > 0 else 0
	#partial switch cb.field.kind {
	case .Null:
	case .Struct:
		total += pad8(val_len)
		for &ch in cb.children {
			total += estimate_builder_body_bytes(&ch)
		}
	case .List:
		total += pad8(val_len) + pad8(len(cb.values))
		for &ch in cb.children {
			total += estimate_builder_body_bytes(&ch)
		}
	case .Utf8, .Binary:
		total += pad8(val_len) + pad8(len(cb.values)) + pad8(len(cb.data))
	case:
		total += pad8(val_len) + pad8(len(cb.values))
	}
	return total
}

@(private)
collect_builder_buffers :: proc(
	cb: ^Col_Builder,
	nodes_out: ^[dynamic]Field_Node,
	bufs_out: ^[dynamic]Buffer_Desc,
	body: ^[dynamic]u8,
	comp_buf: ^[dynamic]u8,
	compression: Compression_Codec,
	a: runtime.Allocator,
) -> runtime.Allocator_Error {
	append(nodes_out, Field_Node{length = cb.length, null_count = cb.null_count}) or_return

	push_buf :: proc(raw: []u8, bufs_out: ^[dynamic]Buffer_Desc, body: ^[dynamic]u8, comp_buf: ^[dynamic]u8, comp: Compression_Codec, a: runtime.Allocator) -> runtime.Allocator_Error {
		// Align body offset to 8 bytes.
		pad := (-len(body^)) & 7
		if pad > 0 {
			zeros: [8]u8
			append(body, ..zeros[:pad]) or_return
		}
		off := i64(len(body^))
		if len(raw) == 0 {
			append(bufs_out, Buffer_Desc{offset = off, length = 0}) or_return
			return nil
		}
		if comp == .None {
			append(body, ..raw) or_return
			append(bufs_out, Buffer_Desc{offset = off, length = i64(len(raw))}) or_return
			return nil
		}
		// Arrow IPC LZ4_FRAME: 8-byte i64le uncompressed length (or -1 if stored raw) + LZ4 frame.
		clear(comp_buf)
		cerr := lz4.compress_frame(comp_buf, raw, allocator = a)
		hdr: [8]u8 = ---
		if cerr != nil || len(comp_buf^) >= len(raw) {
			// Store uncompressed with -1 header when compression does not shrink.
			intrinsics.unaligned_store((^i64le)(&hdr[0]), i64le(-1))
			append(body, ..hdr[:]) or_return
			append(body, ..raw) or_return
			append(bufs_out, Buffer_Desc{offset = off, length = i64(8 + len(raw))}) or_return
			return nil
		}
		intrinsics.unaligned_store((^i64le)(&hdr[0]), i64le(i64(len(raw))))
		append(body, ..hdr[:]) or_return
		append(body, ..comp_buf[:]) or_return
		append(bufs_out, Buffer_Desc{offset = off, length = i64(8 + len(comp_buf^))}) or_return
		return nil
	}

	val_slice := cb.validity[:] if cb.null_count > 0 else nil
	#partial switch cb.field.kind {
	case .Null:
		// 0 buffers
	case .Struct:
		push_buf(val_slice, bufs_out, body, comp_buf, compression, a) or_return
		for &ch in cb.children {
			collect_builder_buffers(&ch, nodes_out, bufs_out, body, comp_buf, compression, a) or_return
		}
	case .List:
		push_buf(val_slice, bufs_out, body, comp_buf, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, comp_buf, compression, a) or_return
		for &ch in cb.children {
			collect_builder_buffers(&ch, nodes_out, bufs_out, body, comp_buf, compression, a) or_return
		}
	case .Utf8, .Binary:
		push_buf(val_slice, bufs_out, body, comp_buf, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, comp_buf, compression, a) or_return
		push_buf(cb.data[:], bufs_out, body, comp_buf, compression, a) or_return
	case:
		push_buf(val_slice, bufs_out, body, comp_buf, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, comp_buf, compression, a) or_return
	}
	return nil
}

@(private)
write_encapsulated_message :: proc(out: ^ops_write.Out, fb_bytes: []u8, body: []u8) -> (meta_total: i32, body_padded: i64) {
	pad_meta := (-len(fb_bytes)) & 7
	meta_size := i32(len(fb_bytes) + pad_meta)

	hdr: [8]u8 = ---
	intrinsics.unaligned_store((^u32le)(&hdr[0]), u32le(CONTINUATION))
	intrinsics.unaligned_store((^i32le)(&hdr[4]), i32le(meta_size))
	ops_write.put(out, hdr[:])
	ops_write.put(out, fb_bytes)
	if pad_meta > 0 {
		zeros: [8]u8
		ops_write.put(out, zeros[:pad_meta])
	}

	pad_body := (-len(body)) & 7
	if len(body) > 0 {
		ops_write.put(out, body)
		if pad_body > 0 {
			zeros: [8]u8
			ops_write.put(out, zeros[:pad_body])
		}
	}
	return 8 + meta_size, i64(len(body) + pad_body)
}

@(private, require_results)
write_doc_to_out :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	spec: Spec,
	opts: Write_Options,
	enc: Encode_Options,
	allocator: runtime.Allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if doc == nil || len(doc.nodes) == 0 || u64(opts.node) >= u64(len(doc.nodes)) {
		return {}, ops_write.Refused{opts.node, .Not_A_Table}
	}
	root := opts.node
	rn := doc.nodes[root]
	if rn.role != .Value {
		return {}, tape.Bad_Option{"node"}
	}
	if rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, ops_write.Refused{root, .Partial}
	}

	// Detect `Tabular_Ext` once upfront for row pre-sizing, schema inference, and column-major encoding.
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

	// Collect row node indices with upfront capacity reservation.
	rows_hint := 1
	if rn.kind == .Array {
		if tab_tbl != nil {
			rows_hint = max(int(rn.n) / (int(tab_tbl.width) + 1), 16)
		} else {
			c_cnt := int(rn.spelling & tape.MAX_CHILDREN)
			rows_hint = c_cnt if c_cnt > 0 && c_cnt < int(tape.MAX_CHILDREN) else 64
		}
	}
	rows := make([dynamic]tape.Node_Index, 0, rows_hint, allocator)
	defer delete(rows)
	r := tape.Reader{doc = doc}
	if rn.kind == .Array {
		c, p, cerr := tape.children(r, root, allocator)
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

	text_scratch := make([dynamic]u8, 0, 256, allocator)
	defer delete(text_scratch)

	// Infer schema unless caller provided one.
	inferred: Schema
	schema := enc.schema
	if schema == nil {
		inferred = infer_table_schema(doc, rows[:], opts.sort_keys, tab_tbl, tab_keys, &text_scratch, allocator) or_return
		schema = &inferred
	} else if schema.big_endian || !validate_write_fields(schema.fields, 0) {
		return {}, tape.Bad_Option{"schema"}
	}
	defer if enc.schema == nil {
		destroy_schema(&inferred)
	}

	written_offset := i64(0)
	if spec == .File {
		magic_hdr := [FILE_HEADER_LEN]u8{'A', 'R', 'R', 'O', 'W', '1', 0, 0}
		ops_write.put(out, magic_hdr[:])
		written_offset += FILE_HEADER_LEN
	}

	// Write Schema Message.
	fbb: Fb_Builder
	fbb_init(&fbb, 512, allocator) or_return
	defer fbb_destroy(&fbb)
	encode_schema_message(&fbb, schema, allocator) or_return
	sm_len, _ := write_encapsulated_message(out, fbb_bytes(&fbb), nil)
	written_offset += i64(sm_len)
	if out.err != nil {
		return {}, out.err
	}

	batch_size := enc.batch_rows if enc.batch_rows > 0 else DEFAULT_BATCH_ROWS
	nbatches := (len(rows) + batch_size - 1) / batch_size if len(rows) > 0 else 0
	blocks := make([dynamic]Block_Desc, 0, nbatches, allocator)
	defer delete(blocks)

	// Fast O(1) positional cell index map when source document has `Tabular_Ext` with fixed-width flat rows.
	tab_col_map: []int
	has_tab := false
	if tab_tbl != nil {
		tmap, tmerr := make([]int, len(schema.fields), allocator)
		if tmerr != nil { return {}, tmerr }
		all_fit := true
		for &fld, ci in schema.fields {
			tmap[ci] = -1
			for htok, hi in tab_keys {
				hname, st := tape.decode_text_into(doc, htok, &text_scratch)
				if st == .Out_Of_Memory {
					delete(tmap, allocator)
					return {}, runtime.Allocator_Error.Out_Of_Memory
				}
				if st != .Ok {
					all_fit = false
					break
				}
				if hname == fld.name {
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
			delete(tmap, allocator)
		}
	}
	defer delete(tab_col_map, allocator)

	// Allocate reusable per-batch builders and scratch buffers ONCE outside the batch loop.
	first_batch_rows := min(batch_size, len(rows))
	builders := make([]Col_Builder, len(schema.fields), allocator) or_return
	defer {
		for &cb in builders {
			destroy_col_builder(&cb, allocator)
		}
		delete(builders, allocator)
	}
	for &fld, ci in schema.fields {
		init_col_builder(&builders[ci], &fld, first_batch_rows, allocator) or_return
	}

	fnodes := make([dynamic]Field_Node, 0, len(schema.fields) * 2, allocator)
	defer delete(fnodes)
	fbufs := make([dynamic]Buffer_Desc, 0, len(schema.fields) * 3, allocator)
	defer delete(fbufs)
	body := make([dynamic]u8, allocator)
	defer delete(body)
	comp_buf := make([dynamic]u8, allocator)
	defer delete(comp_buf)
	row_vals: []tape.Node_Index
	if !has_tab && len(schema.fields) > 0 {
		rv, rverr := make([]tape.Node_Index, len(schema.fields), allocator)
		if rverr != nil { return {}, rverr }
		row_vals = rv
	}
	defer delete(row_vals, allocator)

	tab_stride := tape.Node_Index(tab_tbl.width + 1) if has_tab else 0
	ncols := len(builders)

	for start := 0; start < len(rows); start += batch_size {
		end := min(start + batch_size, len(rows))
		batch_rows := end - start
		if start > 0 {
			for &cb in builders {
				reset_col_builder(&cb) or_return
			}
		}

		// Check if every row in this batch is a uniform fixed-stride tabular row.
		uniform_tab := has_tab && batch_rows > 0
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

		if uniform_tab {
			first_row := rows[start]
			for &cb, ci in builders {
				tci := tab_col_map[ci]
				if tci >= 0 {
					append_tabular_column(&cb, doc, first_row + 1 + tape.Node_Index(tci), tab_stride, batch_rows, &text_scratch, allocator) or_return
				} else {
					for _ in 0 ..< batch_rows {
						col_append_null(&cb) or_return
					}
				}
			}
		} else if has_tab {
			for ri in start ..< end {
				row_at := rows[ri]
				use_tab := row_at == tab_tbl.first_row + tape.Node_Index(ri) * tab_stride &&
					int(doc.nodes[row_at].n) == int(tab_stride)
				if use_tab {
					for &cb, ci in builders {
						tci := tab_col_map[ci]
						if tci >= 0 {
							col_append_node(&cb, doc, row_at + 1 + tape.Node_Index(tci), &text_scratch, allocator) or_return
						} else {
							col_append_null(&cb) or_return
						}
					}
				} else {
					for &cb in builders {
						val, p := tape.member(r, row_at, cb.field.name)
						if p == .Found {
							col_append_node(&cb, doc, val, &text_scratch, allocator) or_return
						} else {
							col_append_null(&cb) or_return
						}
					}
				}
			}
		} else {
			// Single-pass child walk per row object with positional key hint.
			for ri in start ..< end {
				row_at := rows[ri]
				for ci in 0 ..< ncols {
					row_vals[ci] = tape.NO_NODE
				}
				c, p, cerr := tape.children(r, row_at, allocator)
				if cerr != nil { return {}, cerr }
				if p != .Found { return {}, ops_write.Refused{row_at, .Partial} }
				defer tape.destroy_children(&c)
				hint := 0
				for {
					key, val, cp := tape.next_child(r, &c)
					if cp == .Missing { break }
					if cp != .Found { return {}, ops_write.Refused{row_at, .Partial} }
					kname := read_key_into(doc, r, c, key, &text_scratch) or_return
					if hint < ncols && builders[hint].field.name == kname {
						row_vals[hint] = val
						hint += 1
					} else {
						for &cb, ci in builders {
							if cb.field.name == kname {
								row_vals[ci] = val
								hint = ci + 1
								break
							}
						}
					}
				}
				for &cb, ci in builders {
					if row_vals[ci] != tape.NO_NODE {
						col_append_node(&cb, doc, row_vals[ci], &text_scratch, allocator) or_return
					} else {
						col_append_null(&cb) or_return
					}
				}
			}
		}

		clear(&fnodes)
		clear(&fbufs)
		clear(&body)
		if enc.compression == .None {
			est_body := 0
			for &cb in builders {
				est_body += estimate_builder_body_bytes(&cb)
			}
			if est_body > cap(body) {
				reserve(&body, est_body) or_return
			}
		}

		for &cb in builders {
			collect_builder_buffers(&cb, &fnodes, &fbufs, &body, &comp_buf, enc.compression, allocator) or_return
		}
		// Pad body to 8 bytes so `bodyLength` matches padded payload.
		if bpad := (-len(body)) & 7; bpad > 0 {
			zeros: [8]u8
			append(&body, ..zeros[:bpad]) or_return
		}

		fbb_reset(&fbb)
		encode_record_batch_message(&fbb, i64(batch_rows), fnodes[:], fbufs[:], i64(len(body)), enc.compression) or_return
		blk_off := written_offset
		mlen, blen := write_encapsulated_message(out, fbb_bytes(&fbb), body[:])
		written_offset += i64(mlen) + blen
		append(&blocks, Block_Desc{offset = blk_off, meta_length = mlen, body_length = blen}) or_return
		if out.err != nil {
			return {}, out.err
		}
	}

	// Write EOS marker (8 bytes: 0xFFFFFFFF 0x00000000).
	eos: [8]u8
	intrinsics.unaligned_store((^u32le)(&eos[0]), u32le(CONTINUATION))
	ops_write.put(out, eos[:])
	written_offset += 8

	if spec == .File {
		fbb_reset(&fbb)
		encode_footer(&fbb, schema, blocks[:], allocator) or_return
		fbytes := fbb_bytes(&fbb)
		ops_write.put(out, fbytes)
		flen_raw: [4]u8 = ---
		intrinsics.unaligned_store((^i32le)(&flen_raw[0]), i32le(i32(len(fbytes))))
		ops_write.put(out, flen_raw[:])
		ops_write.put(out, transmute([]u8)string(MAGIC))
	}

	if out.err != nil {
		return {}, out.err
	}
	return doc.present, nil
}
