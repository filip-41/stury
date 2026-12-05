package arrow

import "base:intrinsics"
import "base:runtime"
import "core:compress/lz4"
import "core:io"
import "core:slice"
import "core:strings"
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

@(private, require_results)
infer_merge_value :: proc(
	doc: ^tape.Document,
	at: tape.Node_Index,
	dst: ^Inferred_Field,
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
		num, ok := tape.node_number(doc, at)
		if !ok {
			return ops_write.Refused{at, .No_Spelling}
		}
		switch num.kind {
		case .Int:
			v := i64(num.bits)
			if v < 0 {
				dst.has_neg_int = true
			}
			if !dst.seen || dst.kind == .Null {
				dst.kind, dst.bit_width, dst.is_signed, dst.seen = .Int, 64, true, true
			} else if dst.kind == .Int && !dst.is_signed {
				// Negative signed int mixed with unsigned int widens to f64; non-negative fits in uint64.
				if v < 0 {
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
			infer_merge_value(doc, val, dst.elem, a, depth + 1) or_return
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
		buf: [256]u8 = ---
		for {
			key, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return ops_write.Refused{at, .Partial} }
			kname, kheap := read_key_string(doc, r, c, key, buf[:], a) or_return
			defer if kheap != nil { delete(kheap, a) }
			child: ^Inferred_Field
			for existing in dst.children {
				if existing.name == kname {
					child = existing
					break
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
			}
			infer_merge_value(doc, val, child, a, depth + 1) or_return
		}
		return nil
	}
	return ops_write.Refused{at, .No_Spelling}
}

@(private, require_results)
read_key_string :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	c: tape.Children,
	key: tape.Node_Index,
	stack_buf: []u8,
	a: runtime.Allocator,
) -> (s: string, heap_buf: []u8, err: Write_Error) {
	tok := tape.cell_key(r, c) if key == tape.NO_NODE else doc.nodes[key]
	if text, ok := tape.node_text(doc, tok, stack_buf); ok {
		return text, nil, nil
	}
	room := tape.text_room(doc, tok)
	if room <= 0 {
		return "", nil, ops_write.Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
	}
	heap, aerr := make([]u8, room, a)
	if aerr != nil {
		return "", nil, aerr
	}
	text, ok := tape.node_text(doc, tok, heap)
	if !ok {
		delete(heap, a)
		return "", nil, ops_write.Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
	}
	return text, heap, nil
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
	a: runtime.Allocator,
) -> (schema: Schema, err: Write_Error) {
	schema.allocator = a
	cols := make([dynamic]^Inferred_Field, a)
	defer {
		for c in cols {
			destroy_inferred_field(c, a)
		}
		delete(cols)
	}

	seen_in_row := make([dynamic]bool, a)
	defer delete(seen_in_row)

	r := tape.Reader{doc = doc}
	buf: [256]u8 = ---
	for row_at, ri in rows {
		if doc.nodes[row_at].kind != .Object {
			return {}, ops_write.Refused{row_at, .Not_A_Table}
		}
		c, p, cerr := tape.children(r, row_at, a)
		if cerr != nil { return {}, cerr }
		if p != .Found { return {}, ops_write.Refused{row_at, .Partial} }
		defer tape.destroy_children(&c)

		prev_cols := len(cols)
		if rerr := resize(&seen_in_row, prev_cols); rerr != nil {
			return {}, rerr
		}
		for j in 0 ..< prev_cols {
			seen_in_row[j] = false
		}

		for {
			key, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return {}, ops_write.Refused{row_at, .Partial} }
			kname, kheap := read_key_string(doc, r, c, key, buf[:], a) or_return
			defer if kheap != nil { delete(kheap, a) }
			ci := -1
			for existing, j in cols {
				if existing.name == kname {
					ci = j
					break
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
			} else if ci < prev_cols {
				seen_in_row[ci] = true
			}
			infer_merge_value(doc, val, cols[ci], a) or_return
		}
		for j in 0 ..< prev_cols {
			if !seen_in_row[j] {
				cols[j].nullable = true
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
	validity:   [dynamic]u8,
	values:     [dynamic]u8, // fixed-width data, bit-packed bools, or 32-bit offsets
	data:       [dynamic]u8, // UTF-8 / Binary payload bytes
	children:   []Col_Builder,
}

@(private)
init_col_builder :: proc(cb: ^Col_Builder, f: ^Field, a: runtime.Allocator) -> runtime.Allocator_Error {
	cb^ = {field = f}
	cb.validity.allocator = a
	cb.values.allocator = a
	cb.data.allocator = a
	if f.kind == .Utf8 || f.kind == .Binary || f.kind == .List {
		// Arrow offsets start with leading 0 (`i32le`).
		z := [4]u8{}
		append(&cb.values, ..z[:]) or_return
	}
	if len(f.children) > 0 {
		ch := make([]Col_Builder, len(f.children), a) or_return
		cb.children = ch
		for &cf, i in f.children {
			if err := init_col_builder(&cb.children[i], &cf, a); err != nil {
				destroy_col_builder(cb, a)
				return err
			}
		}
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

@(private)
set_bitmap_bit :: proc(buf: ^[dynamic]u8, idx: int, val: bool) -> runtime.Allocator_Error {
	byte_idx := idx >> 3
	if byte_idx >= len(buf^) {
		old := len(buf^)
		resize(buf, byte_idx + 1) or_return
		for k in old ..< len(buf^) {
			buf[k] = 0
		}
	}
	if val {
		buf[byte_idx] |= u8(1) << uint(idx & 7)
	}
	return nil
}

@(private)
append_i32_le :: proc(buf: ^[dynamic]u8, v: i32) -> runtime.Allocator_Error {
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
		set_bitmap_bit(&cb.validity, idx, false) or_return
	}
	#partial switch cb.field.kind {
	case .Null:
	case .Bool:
		set_bitmap_bit(&cb.values, idx, false) or_return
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
	set_bitmap_bit(&cb.validity, idx, true) or_return
	#partial switch cb.field.kind {
	case .Bool:
		if t.kind != .True && t.kind != .False {
			return ops_write.Refused{at, .No_Spelling}
		}
		set_bitmap_bit(&cb.values, idx, t.kind == .True) or_return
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
		stack: [512]u8 = ---
		s, ok := tape.node_text(doc, at, stack[:])
		if ok {
			if len(s) != w { return ops_write.Refused{at, .No_Spelling} }
			append(&cb.values, ..transmute([]u8)s) or_return
		} else {
			room := tape.text_room(doc, at)
			if room <= 0 { return ops_write.Refused{at, .No_Spelling} }
			heap := make([]u8, room, a) or_return
			defer delete(heap, a)
			s2, ok2 := tape.node_text(doc, at, heap)
			if !ok2 || len(s2) != w { return ops_write.Refused{at, .No_Spelling} }
			append(&cb.values, ..transmute([]u8)s2) or_return
		}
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
		stack: [512]u8 = ---
		s, ok := tape.node_text(doc, at, stack[:])
		if ok {
			if u64(len(cb.data)) + u64(len(s)) > u64(max(i32)) {
				return ops_write.Refused{at, .No_Spelling}
			}
			append(&cb.data, ..transmute([]u8)s) or_return
		} else {
			room := tape.text_room(doc, at)
			if room <= 0 {
				return ops_write.Refused{at, .No_Spelling}
			}
			heap := make([]u8, room, a) or_return
			defer delete(heap, a)
			s2, ok2 := tape.node_text(doc, at, heap)
			if !ok2 || u64(len(cb.data)) + u64(len(s2)) > u64(max(i32)) {
				return ops_write.Refused{at, .No_Spelling}
			}
			append(&cb.data, ..transmute([]u8)s2) or_return
		}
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
			col_append_node(&cb.children[0], doc, val, a, depth + 1) or_return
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
		for &ch in cb.children {
			val, p := tape.member(r, at, ch.field.name)
			if p == .Found {
				col_append_node(&ch, doc, val, a, depth + 1) or_return
			} else {
				col_append_null(&ch) or_return
			}
		}
	case:
		return ops_write.Refused{at, .No_Spelling}
	}
	return nil
}

@(private)
collect_builder_buffers :: proc(
	cb: ^Col_Builder,
	nodes_out: ^[dynamic]Field_Node,
	bufs_out: ^[dynamic]Buffer_Desc,
	body: ^[dynamic]u8,
	compression: Compression_Codec,
	a: runtime.Allocator,
) -> runtime.Allocator_Error {
	append(nodes_out, Field_Node{length = cb.length, null_count = cb.null_count}) or_return

	push_buf :: proc(raw: []u8, bufs_out: ^[dynamic]Buffer_Desc, body: ^[dynamic]u8, comp: Compression_Codec, a: runtime.Allocator) -> runtime.Allocator_Error {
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
		comp_buf := make([dynamic]u8, a)
		defer delete(comp_buf)
		cerr := lz4.compress_frame(&comp_buf, raw, allocator = a)
		hdr: [8]u8 = ---
		if cerr != nil || len(comp_buf) >= len(raw) {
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
		append(bufs_out, Buffer_Desc{offset = off, length = i64(8 + len(comp_buf))}) or_return
		return nil
	}

	val_slice := cb.validity[:] if cb.null_count > 0 else nil
	#partial switch cb.field.kind {
	case .Null:
		// 0 buffers
	case .Struct:
		push_buf(val_slice, bufs_out, body, compression, a) or_return
		for &ch in cb.children {
			collect_builder_buffers(&ch, nodes_out, bufs_out, body, compression, a) or_return
		}
	case .List:
		push_buf(val_slice, bufs_out, body, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, compression, a) or_return
		for &ch in cb.children {
			collect_builder_buffers(&ch, nodes_out, bufs_out, body, compression, a) or_return
		}
	case .Utf8, .Binary:
		push_buf(val_slice, bufs_out, body, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, compression, a) or_return
		push_buf(cb.data[:], bufs_out, body, compression, a) or_return
	case:
		push_buf(val_slice, bufs_out, body, compression, a) or_return
		push_buf(cb.values[:], bufs_out, body, compression, a) or_return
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

	// Collect row node indices.
	rows := make([dynamic]tape.Node_Index, allocator)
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

	// Infer schema unless caller provided one.
	inferred: Schema
	schema := enc.schema
	if schema == nil {
		inferred = infer_table_schema(doc, rows[:], opts.sort_keys, allocator) or_return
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
	blocks := make([dynamic]Block_Desc, allocator)
	defer delete(blocks)

	// Fast O(1) positional cell index map when source document has `Tabular_Ext` with fixed-width flat rows.
	tab_col_map: []int
	tab_tbl: tape.Table
	has_tab := false
	if doc.ext != nil {
		if tab_ext, is_tab := &doc.ext.format.(tape.Tabular_Ext); is_tab {
			for tbl in tab_ext.tables {
				if tbl.node == root && tbl.width > 0 && tbl.keys_n == tbl.width && bool(tbl.unique_keys) &&
					int(tbl.keys_lo) + int(tbl.keys_n) <= len(tab_ext.keys) {
					hdr_keys := tab_ext.keys[tbl.keys_lo:][:tbl.keys_n]
					tmap, tmerr := make([]int, len(schema.fields), allocator)
					if tmerr != nil { return {}, tmerr }
					kbuf: [256]u8 = ---
					all_fit := true
					for &fld, ci in schema.fields {
						tmap[ci] = -1
						for htok, hi in hdr_keys {
							hname, ok := tape.node_text(doc, htok, kbuf[:])
							if !ok {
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
						tab_tbl = tbl
						has_tab = true
					} else {
						delete(tmap, allocator)
					}
					break
				}
			}
		}
	}
	defer delete(tab_col_map, allocator)

	for start := 0; start < len(rows); start += batch_size {
		end := min(start + batch_size, len(rows))
		builders := make([]Col_Builder, len(schema.fields), allocator) or_return
		defer {
			for &cb in builders {
				destroy_col_builder(&cb, allocator)
			}
			delete(builders, allocator)
		}
		for &fld, ci in schema.fields {
			init_col_builder(&builders[ci], &fld, allocator) or_return
		}

		for ri in start ..< end {
			row_at := rows[ri]
			use_tab := has_tab &&
				row_at == tab_tbl.first_row + tape.Node_Index(ri) * tape.Node_Index(tab_tbl.width + 1) &&
				int(doc.nodes[row_at].n) == int(tab_tbl.width) + 1
			if use_tab {
				for &cb, ci in builders {
					tci := tab_col_map[ci]
					if tci >= 0 {
						col_append_node(&cb, doc, row_at + 1 + tape.Node_Index(tci), allocator) or_return
					} else {
						col_append_null(&cb) or_return
					}
				}
			} else {
				for &cb in builders {
					val, p := tape.member(r, row_at, cb.field.name)
					if p == .Found {
						col_append_node(&cb, doc, val, allocator) or_return
					} else {
						col_append_null(&cb) or_return
					}
				}
			}
		}

		fnodes := make([dynamic]Field_Node, allocator)
		defer delete(fnodes)
		fbufs := make([dynamic]Buffer_Desc, allocator)
		defer delete(fbufs)
		body := make([dynamic]u8, allocator)
		defer delete(body)

		for &cb in builders {
			collect_builder_buffers(&cb, &fnodes, &fbufs, &body, enc.compression, allocator) or_return
		}
		// Pad body to 8 bytes so `bodyLength` matches padded payload.
		if bpad := (-len(body)) & 7; bpad > 0 {
			zeros: [8]u8
			append(&body, ..zeros[:bpad]) or_return
		}

		fbb_destroy(&fbb)
		fbb_init(&fbb, 512, allocator) or_return
		encode_record_batch_message(&fbb, i64(end - start), fnodes[:], fbufs[:], i64(len(body)), enc.compression) or_return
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
		fbb_destroy(&fbb)
		fbb_init(&fbb, 512, allocator) or_return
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
