package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Arrow C Data Interface importer (`c_import_doc`): imports an external `C_Arrow_Schema`
// + `C_Arrow_Array` (supporting all primitive ints/uints/floats, bool, null, Utf8/LargeUtf8/Utf8View,
// Binary/LargeBinary/BinaryView/FixedSizeBinary, dates/times/timestamps, decimals, List/LargeList/
// FixedSizeList/Struct/Map, and non-zero slice offsets) into an owned `tape.Document`.

@(private = "file")
C_Imp_Kind :: enum u8 {
	Null,
	Bool,
	Int,
	Float,
	Utf8,
	Large_Utf8,
	Utf8_View,
	Binary,
	Large_Binary,
	Binary_View,
	Fixed_Size_Bin,
	Date,
	Time,
	Timestamp,
	Decimal,
	List,
	Large_List,
	Fixed_Size_List,
	Struct,
	Map,
}

@(private = "file")
C_Imp_Field :: struct {
	name:       string,
	kind:       C_Imp_Kind,
	nullable:   bool,
	bit_width:  i32,
	is_signed:  bool,
	precision:  Float_Precision,
	dec_prec:   i32,
	dec_scale:  i32,
	date_unit:  Date_Unit,
	time_unit:  Time_Unit,
	timezone:   string,
	children:   []C_Imp_Field,
	name_lo:    u64,
	name_n:     u32,
}

@(private = "file")
destroy_imp_field :: proc(f: ^C_Imp_Field, a: runtime.Allocator) {
	for &c in f.children {
		destroy_imp_field(&c, a)
	}
	delete(f.children, a)
	f^ = {}
}

@(private = "file", require_results)
parse_ascii_int :: proc "contextless" (s: string) -> (val: i32, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	neg := false
	i := 0
	if s[0] == '-' {
		neg = true
		i = 1
		if i == len(s) { return 0, false }
	}
	acc := i64(0)
	for ; i < len(s); i += 1 {
		ch := s[i]
		if ch < '0' || ch > '9' { return 0, false }
		acc = acc * 10 + i64(ch - '0')
		if acc > i64(max(i32)) + 1 { return 0, false }
	}
	if neg {
		acc = -acc
		if acc < i64(min(i32)) { return 0, false }
	} else if acc > i64(max(i32)) {
		return 0, false
	}
	return i32(acc), true
}

@(private = "file", require_results)
parse_c_schema :: proc(
	s: ^C_Arrow_Schema,
	depth: int,
	total_fields: ^int,
	has_dates: ^bool,
	a: runtime.Allocator,
) -> (out: C_Imp_Field, err: tape.Error) {
	if depth > 64 {
		return {}, tape.Exceeded{at = 0, kind = .Depth}
	}
	total_fields^ += 1
	if total_fields^ > 65_536 {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if s == nil || s.release == nil || s.format == nil {
		return {}, fault_at(0, .Bad_Message)
	}
	if s.dictionary != nil {
		return {}, fault_at(0, .Unsupported_Type)
	}
	if s.n_children < 0 || s.n_children > 65_536 || (s.n_children > 0 && s.children == nil) {
		return {}, fault_at(0, .Bad_Message)
	}
	f: C_Imp_Field
	ok := false
	defer if !ok {
		destroy_imp_field(&f, a)
	}
	if s.name != nil {
		f.name = string(s.name)
		if u64(len(f.name)) > u64(max(u32)) {
			return {}, fault_at(0, .Bad_Message)
		}
		if len(f.name) > 0 && !kernel.utf8_valid(transmute([]u8)f.name) {
			return {}, fault_at(0, .Invalid_Utf8)
		}
	}
	f.nullable = (s.flags & C_ARROW_FLAG_NULLABLE) != 0

	fmt_s := string(s.format)
	switch fmt_s {
	case "n":  f.kind = .Null
	case "b":  f.kind = .Bool
	case "c":  f.kind = .Int; f.bit_width = 8;  f.is_signed = true
	case "C":  f.kind = .Int; f.bit_width = 8;  f.is_signed = false
	case "s":  f.kind = .Int; f.bit_width = 16; f.is_signed = true
	case "S":  f.kind = .Int; f.bit_width = 16; f.is_signed = false
	case "i":  f.kind = .Int; f.bit_width = 32; f.is_signed = true
	case "I":  f.kind = .Int; f.bit_width = 32; f.is_signed = false
	case "l":  f.kind = .Int; f.bit_width = 64; f.is_signed = true
	case "L":  f.kind = .Int; f.bit_width = 64; f.is_signed = false
	case "e":  f.kind = .Float; f.precision = .Half
	case "f":  f.kind = .Float; f.precision = .Single
	case "g":  f.kind = .Float; f.precision = .Double
	case "u":  f.kind = .Utf8
	case "U":  f.kind = .Large_Utf8
	case "vu": f.kind = .Utf8_View
	case "z":  f.kind = .Binary
	case "Z":  f.kind = .Large_Binary
	case "vz": f.kind = .Binary_View
	case "tdD": f.kind = .Date; f.date_unit = .Day; has_dates^ = true
	case "tdm": f.kind = .Date; f.date_unit = .Millisecond; has_dates^ = true
	case "tts": f.kind = .Time; f.time_unit = .Second; f.bit_width = 32; has_dates^ = true
	case "ttm": f.kind = .Time; f.time_unit = .Millisecond; f.bit_width = 32; has_dates^ = true
	case "ttu": f.kind = .Time; f.time_unit = .Microsecond; f.bit_width = 64; has_dates^ = true
	case "ttn": f.kind = .Time; f.time_unit = .Nanosecond; f.bit_width = 64; has_dates^ = true
	case "+l":  f.kind = .List
	case "+L":  f.kind = .Large_List
	case "+s":  f.kind = .Struct
	case "+m":  f.kind = .Map
	case:
		if len(fmt_s) > 2 && fmt_s[:2] == "w:" {
			w, wok := parse_ascii_int(fmt_s[2:])
			if !wok || w < 0 { return {}, fault_at(0, .Unsupported_Type) }
			f.kind = .Fixed_Size_Bin
			f.bit_width = w
		} else if len(fmt_s) > 3 && fmt_s[:3] == "+w:" {
			w, wok := parse_ascii_int(fmt_s[3:])
			if !wok || w < 0 { return {}, fault_at(0, .Unsupported_Type) }
			f.kind = .Fixed_Size_List
			f.bit_width = w
		} else if len(fmt_s) >= 4 && fmt_s[:2] == "ts" && fmt_s[3] == ':' {
			f.kind = .Timestamp
			switch fmt_s[2] {
			case 's': f.time_unit = .Second
			case 'm': f.time_unit = .Millisecond
			case 'u': f.time_unit = .Microsecond
			case 'n': f.time_unit = .Nanosecond
			case:     return {}, fault_at(0, .Unsupported_Type)
			}
			f.timezone = fmt_s[4:]
			if len(f.timezone) > 0 && !kernel.utf8_valid(transmute([]u8)f.timezone) {
				return {}, fault_at(0, .Invalid_Utf8)
			}
			has_dates^ = true
		} else if len(fmt_s) > 2 && fmt_s[:2] == "d:" {
			rest := fmt_s[2:]
			c1 := -1
			c2 := -1
			for idx in 0 ..< len(rest) {
				if rest[idx] == ',' {
					if c1 < 0 { c1 = idx } else if c2 < 0 { c2 = idx } else { return {}, fault_at(0, .Unsupported_Type) }
				}
			}
			if c1 <= 0 { return {}, fault_at(0, .Unsupported_Type) }
			prec, pok := parse_ascii_int(rest[:c1])
			scale_s := rest[c1 + 1:c2] if c2 >= 0 else rest[c1 + 1:]
			scale, sok := parse_ascii_int(scale_s)
			bw := i32(128)
			if c2 >= 0 {
				bw_v, bok := parse_ascii_int(rest[c2 + 1:])
				if !bok { return {}, fault_at(0, .Unsupported_Type) }
				bw = bw_v
			}
			max_p := i32(38) if bw == 128 else i32(76)
			if !pok || !sok || (bw != 128 && bw != 256) || prec <= 0 || prec > max_p || scale < -76 || scale > 76 {
				return {}, fault_at(0, .Unsupported_Type)
			}
			f.kind = .Decimal
			f.dec_prec = prec
			f.dec_scale = scale
			f.bit_width = bw
		} else {
			return {}, fault_at(0, .Unsupported_Type)
		}
	}

	if s.n_children > 0 {
		ch := make([]C_Imp_Field, int(s.n_children), a) or_return
		f.children = ch
		for i in 0 ..< int(s.n_children) {
			f.children[i] = parse_c_schema(s.children[i], depth + 1, total_fields, has_dates, a) or_return
		}
	}

	// Verify child counts match structural type.
	switch f.kind {
	case .Struct:
	case .List, .Large_List, .Fixed_Size_List:
		if len(f.children) != 1 { return {}, fault_at(0, .Unsupported_Type) }
	case .Map:
		if len(f.children) != 1 || f.children[0].kind != .Struct || len(f.children[0].children) != 2 {
			return {}, fault_at(0, .Unsupported_Type)
		}
	case .Null, .Bool, .Int, .Float, .Utf8, .Large_Utf8, .Utf8_View, .Binary, .Large_Binary, .Binary_View,
	     .Fixed_Size_Bin, .Date, .Time, .Timestamp, .Decimal:
		if len(f.children) != 0 { return {}, fault_at(0, .Unsupported_Type) }
	}

	ok = true
	return f, nil
}

@(private = "file", require_results)
c_imp_validate_offsets :: proc "contextless" (
	$T: typeid,
	buf: rawptr,
	offset, length: i64,
	check_max: bool,
	max_end: i64,
) -> (first, last: i64, ok: bool) {
	if length <= 0 {
		return 0, 0, true
	}
	if buf == nil {
		return 0, 0, false
	}
	V :: i32 when size_of(T) == 4 else i64
	op := ([^]T)(buf)
	first_v := V(intrinsics.unaligned_load(&op[offset]))
	if first_v < 0 {
		return 0, 0, false
	}
	prev_v := first_v
	for r := i64(1); r <= length; r += 1 {
		cur_v := V(intrinsics.unaligned_load(&op[offset + r]))
		when size_of(T) == 8 {
			if cur_v < prev_v || u64(cur_v - prev_v) > u64(max(u32)) {
				return 0, 0, false
			}
		} else {
			if cur_v < prev_v {
				return 0, 0, false
			}
		}
		prev_v = cur_v
	}
	if check_max && i64(prev_v) > max_end {
		return 0, 0, false
	}
	return i64(first_v), i64(prev_v), true
}

@(private = "file", require_results)
validate_c_array_tree :: proc(f: ^C_Imp_Field, arr: ^C_Arrow_Array, depth: int) -> tape.Error {
	if depth > 64 {
		return tape.Exceeded{at = 0, kind = .Depth}
	}
	if arr == nil || arr.release == nil || arr.length < 0 || arr.offset < 0 || arr.n_buffers < 0 || arr.n_children < 0 {
		return fault_at(0, .Bad_Batch)
	}
	if arr.null_count < -1 || arr.null_count > arr.length {
		return fault_at(0, .Bad_Batch)
	}
	if arr.offset > max(i64) - arr.length {
		return fault_at(0, .Bad_Batch)
	}
	if arr.dictionary != nil {
		return fault_at(0, .Unsupported_Type)
	}
	if arr.n_children != i64(len(f.children)) || (arr.n_children > 0 && arr.children == nil) {
		return fault_at(0, .Bad_Batch)
	}
	if arr.n_buffers > 0 && arr.buffers == nil {
		return fault_at(0, .Bad_Batch)
	}
	if f.kind == .Null {
		if arr.n_buffers != 0 || (arr.null_count != -1 && arr.null_count != arr.length) {
			return fault_at(0, .Bad_Batch)
		}
	} else if arr.null_count > 0 && (arr.n_buffers == 0 || arr.buffers[0] == nil) {
		return fault_at(0, .Bad_Batch)
	}

	switch f.kind {
	case .Null:
	case .Struct, .Fixed_Size_List:
		if arr.n_buffers != 1 { return fault_at(0, .Bad_Batch) }
	case .List, .Large_List, .Map:
		if arr.n_buffers != 2 { return fault_at(0, .Bad_Batch) }
		if arr.offset > max(i64) - arr.length - 1 { return fault_at(0, .Bad_Batch) }
		ow := i64(8) if f.kind == .Large_List else i64(4)
		if arr.offset + arr.length + 1 > max(i64) / ow { return fault_at(0, .Bad_Batch) }
		if arr.length > 0 && arr.buffers[1] == nil { return fault_at(0, .Bad_Batch) }
	case .Utf8, .Large_Utf8, .Binary, .Large_Binary:
		if arr.n_buffers != 3 { return fault_at(0, .Bad_Batch) }
		if arr.offset > max(i64) - arr.length - 1 { return fault_at(0, .Bad_Batch) }
		is_large := f.kind == .Large_Utf8 || f.kind == .Large_Binary
		ow := i64(8) if is_large else i64(4)
		if arr.offset + arr.length + 1 > max(i64) / ow { return fault_at(0, .Bad_Batch) }
		if arr.length > 0 && arr.buffers[1] == nil { return fault_at(0, .Bad_Batch) }
		first_o, last_o: i64
		ok_o: bool
		if is_large {
			first_o, last_o, ok_o = c_imp_validate_offsets(i64le, arr.buffers[1], arr.offset, arr.length, false, 0)
		} else {
			first_o, last_o, ok_o = c_imp_validate_offsets(i32le, arr.buffers[1], arr.offset, arr.length, false, 0)
		}
		if !ok_o { return fault_at(0, .Bad_Offsets) }
		if last_o > first_o && arr.buffers[2] == nil { return fault_at(0, .Bad_Batch) }
	case .Utf8_View, .Binary_View:
		// Mandatory buffers: [validity, views, data_0..data_{k-1}, variadic_lengths].
		if arr.n_buffers < 3 || arr.n_buffers > 3 + 65_536 { return fault_at(0, .Bad_Batch) }
		if arr.offset + arr.length > max(i64) / 16 { return fault_at(0, .Bad_Batch) }
		if arr.length > 0 && arr.buffers[1] == nil { return fault_at(0, .Bad_Batch) }
		k := arr.n_buffers - 3
		if k > 0 && arr.buffers[2 + k] == nil { return fault_at(0, .Bad_Batch) }
	case .Fixed_Size_Bin:
		if arr.n_buffers != 2 { return fault_at(0, .Bad_Batch) }
		w := c_imp_fixed_width(f)
		if w > 0 {
			if arr.offset + arr.length > max(i64) / i64(w) { return fault_at(0, .Bad_Batch) }
			if arr.length > 0 && arr.buffers[1] == nil { return fault_at(0, .Bad_Batch) }
		}
	case .Bool, .Int, .Float, .Date, .Time, .Timestamp, .Decimal:
		if arr.n_buffers != 2 { return fault_at(0, .Bad_Batch) }
		w := c_imp_fixed_width(f)
		if w > 0 && arr.offset + arr.length > max(i64) / i64(w) { return fault_at(0, .Bad_Batch) }
		if arr.length > 0 && arr.buffers[1] == nil { return fault_at(0, .Bad_Batch) }
	}

	for &cf, i in f.children {
		validate_c_array_tree(&cf, arr.children[i], depth + 1) or_return
	}

	#partial switch f.kind {
	case .Struct:
		for i in 0 ..< len(f.children) {
			if arr.offset + arr.length > arr.children[i].length {
				return fault_at(0, .Bad_Batch)
			}
		}
	case .Fixed_Size_List:
		lsz := i64(f.bit_width)
		if lsz > 0 {
			if arr.offset + arr.length > max(i64) / lsz || (arr.offset + arr.length) * lsz > arr.children[0].length {
				return fault_at(0, .Bad_Batch)
			}
		}
	case .List, .Map:
		if _, _, ok := c_imp_validate_offsets(i32le, arr.buffers[1], arr.offset, arr.length, true, arr.children[0].length); !ok {
			return fault_at(0, .Bad_Offsets)
		}
	case .Large_List:
		if _, _, ok := c_imp_validate_offsets(i64le, arr.buffers[1], arr.offset, arr.length, true, arr.children[0].length); !ok {
			return fault_at(0, .Bad_Offsets)
		}
	}
	return nil
}

@(private = "file")
c_imp_copy_names :: proc(f: ^C_Imp_Field, slab: ^[dynamic]u8) -> runtime.Allocator_Error {
	f.name_lo = u64(len(slab^))
	f.name_n = u32(len(f.name))
	if len(f.name) > 0 {
		append(slab, ..transmute([]u8)f.name) or_return
	}
	for &c in f.children {
		c_imp_copy_names(&c, slab) or_return
	}
	return nil
}

@(private = "file")
c_bit_valid :: #force_inline proc "contextless" (bm: rawptr, idx: i64) -> bool #no_bounds_check {
	if bm == nil {
		return true
	}
	p := ([^]u8)(bm)
	return (p[idx >> 3] >> uint(idx & 7)) & 1 != 0
}

@(private = "file")
c_imp_num_spelling :: #force_inline proc "contextless" (f: ^C_Imp_Field) -> u16 {
	if f.kind == .Int {
		if f.is_signed {
			switch f.bit_width {
			case 8:  return tape.BIN_NUM_I8
			case 16: return tape.BIN_NUM_I16
			case 32: return tape.BIN_NUM_I32
			case 64: return tape.BIN_NUM_I64
			}
		} else {
			switch f.bit_width {
			case 8:  return tape.BIN_NUM_U8
			case 16: return tape.BIN_NUM_U16
			case 32: return tape.BIN_NUM_U32
			case 64: return tape.BIN_NUM_U64
			}
		}
	} else if f.kind == .Float {
		switch f.precision {
		case .Half:   return tape.BIN_NUM_F16
		case .Single: return tape.BIN_NUM_F32
		case .Double: return tape.BIN_NUM_F64
		}
	}
	return tape.BIN_NUM_I64
}

@(private = "file")
c_imp_fixed_width :: #force_inline proc "contextless" (f: ^C_Imp_Field) -> int {
	#partial switch f.kind {
	case .Int:            return int(f.bit_width / 8)
	case .Float:
		switch f.precision {
		case .Half:   return 2
		case .Single: return 4
		case .Double: return 8
		}
	case .Date:           return 4 if f.date_unit == .Day else 8
	case .Time:           return 4 if f.bit_width <= 32 else 8
	case .Timestamp:      return 8
	case .Decimal:        return int(f.bit_width / 8)
	case .Fixed_Size_Bin: return int(f.bit_width)
	}
	return 0
}

@(private = "file", require_results)
c_imp_push_node :: #force_inline proc(nodes: ^[dynamic]tape.Node, n: tape.Node) -> tape.Error {
	if u64(len(nodes^)) >= u64(max(u32)) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	return push_node(nodes, n)
}

@(private = "file", require_results)
c_imp_append_slab :: proc(slab: ^[dynamic]u8, bytes: []u8) -> (lo: u64, err: runtime.Allocator_Error) {
	lo = u64(len(slab^))
	if len(bytes) > 0 {
		append(slab, ..bytes) or_return
	}
	return lo, nil
}

@(private = "file", require_results)
c_imp_emit_view_cell :: proc(
	nodes: ^[dynamic]tape.Node,
	slab: ^[dynamic]u8,
	f: ^C_Imp_Field,
	arr: ^C_Arrow_Array,
	pos: i64,
) -> tape.Error {
	if arr.buffers[1] == nil {
		return fault_at(0, .Bad_Batch)
	}
	views := ([^]C_Arrow_Binary_View)(arr.buffers[1])
	v := intrinsics.unaligned_load(&views[pos])
	n := i32(v.length)
	if n < 0 {
		return fault_at(0, .Bad_Batch)
	}
	cell: []u8
	if n <= 12 {
		cell = v.payload[:n]
	} else {
		buf_idx := i32(intrinsics.unaligned_load((^i32le)(&v.payload[4])))
		off := i32(intrinsics.unaligned_load((^i32le)(&v.payload[8])))
		k := arr.n_buffers - 3
		if buf_idx < 0 || i64(buf_idx) >= k || off < 0 {
			return fault_at(0, .Bad_Batch)
		}
		vlengths := ([^]i64)(arr.buffers[2 + k])
		blen := intrinsics.unaligned_load(&vlengths[buf_idx])
		if blen < 0 || i64(off) > blen || i64(n) > blen - i64(off) {
			return fault_at(0, .Bad_Batch)
		}
		dptr := arr.buffers[2 + buf_idx]
		if dptr == nil {
			return fault_at(0, .Bad_Batch)
		}
		cell = ([^]u8)(dptr)[off:][:n]
	}
	if f.kind == .Utf8_View {
		if len(cell) > 0 && !kernel.utf8_valid(cell) {
			return fault_at(0, .Invalid_Utf8)
		}
		lo := c_imp_append_slab(slab, cell) or_return
		return c_imp_push_node(nodes, {lo = lo, n = u32(len(cell)), kind = .String, role = .Value})
	}
	lo := c_imp_append_slab(slab, cell) or_return
	return c_imp_push_node(nodes, {lo = lo, n = u32(len(cell)), kind = .Bytes, role = .Value})
}

@(private = "file", require_results)
c_imp_emit_value :: proc(
	nodes: ^[dynamic]tape.Node,
	counts: ^[dynamic]tape.Child_Count,
	slab: ^[dynamic]u8,
	f: ^C_Imp_Field,
	arr: ^C_Arrow_Array,
	idx: i64,
	depth: int,
) -> tape.Error {
	if depth > 64 {
		return tape.Exceeded{at = 0, kind = .Depth}
	}
	if idx < 0 || idx >= arr.length {
		return fault_at(0, .Bad_Batch)
	}
	pos := arr.offset + idx

	if f.kind == .Null {
		return c_imp_push_node(nodes, {kind = .Null, role = .Value})
	}
	if arr.n_buffers > 0 && !c_bit_valid(arr.buffers[0], pos) {
		return c_imp_push_node(nodes, {kind = .Null, role = .Value})
	}

	switch f.kind {
	case .Null:
		return c_imp_push_node(nodes, {kind = .Null, role = .Value})
	case .Bool:
		bp := ([^]u8)(arr.buffers[1])
		bit := (bp[pos >> 3] >> uint(pos & 7)) & 1 != 0
		return c_imp_push_node(nodes, {kind = .True if bit else .False, role = .Value})
	case .Int, .Float:
		w := c_imp_fixed_width(f)
		src_p := ([^]u8)(arr.buffers[1])[pos * i64(w):][:w]
		lo := c_imp_append_slab(slab, src_p) or_return
		return c_imp_push_node(nodes, {lo = lo, n = u32(w), kind = .Number, role = .Value, spelling = c_imp_num_spelling(f)})
	case .Fixed_Size_Bin:
		w := c_imp_fixed_width(f)
		src_p := ([^]u8)(arr.buffers[1])[pos * i64(w):][:w] if w > 0 else nil
		lo := c_imp_append_slab(slab, src_p) or_return
		return c_imp_push_node(nodes, {lo = lo, n = u32(w), kind = .Bytes, role = .Value})
	case .Utf8, .Binary:
		op := ([^]i32le)(arr.buffers[1])
		lo_o := i64(i32(intrinsics.unaligned_load(&op[pos])))
		hi_o := i64(i32(intrinsics.unaligned_load(&op[pos + 1])))
		if lo_o < 0 || hi_o < lo_o {
			return fault_at(0, .Bad_Offsets)
		}
		n := hi_o - lo_o
		cell: []u8
		if n > 0 {
			if arr.buffers[2] == nil { return fault_at(0, .Bad_Batch) }
			cell = ([^]u8)(arr.buffers[2])[lo_o:][:n]
		}
		if f.kind == .Utf8 {
			if len(cell) > 0 && !kernel.utf8_valid(cell) { return fault_at(0, .Invalid_Utf8) }
			lo := c_imp_append_slab(slab, cell) or_return
			return c_imp_push_node(nodes, {lo = lo, n = u32(n), kind = .String, role = .Value})
		}
		lo := c_imp_append_slab(slab, cell) or_return
		return c_imp_push_node(nodes, {lo = lo, n = u32(n), kind = .Bytes, role = .Value})
	case .Large_Utf8, .Large_Binary:
		op := ([^]i64le)(arr.buffers[1])
		lo_o := i64(intrinsics.unaligned_load(&op[pos]))
		hi_o := i64(intrinsics.unaligned_load(&op[pos + 1]))
		if lo_o < 0 || hi_o < lo_o || u64(hi_o - lo_o) > u64(max(u32)) {
			return fault_at(0, .Bad_Offsets)
		}
		n := hi_o - lo_o
		cell: []u8
		if n > 0 {
			if arr.buffers[2] == nil { return fault_at(0, .Bad_Batch) }
			cell = ([^]u8)(arr.buffers[2])[lo_o:][:n]
		}
		if f.kind == .Large_Utf8 {
			if len(cell) > 0 && !kernel.utf8_valid(cell) { return fault_at(0, .Invalid_Utf8) }
			lo := c_imp_append_slab(slab, cell) or_return
			return c_imp_push_node(nodes, {lo = lo, n = u32(n), kind = .String, role = .Value})
		}
		lo := c_imp_append_slab(slab, cell) or_return
		return c_imp_push_node(nodes, {lo = lo, n = u32(n), kind = .Bytes, role = .Value})
	case .Utf8_View, .Binary_View:
		return c_imp_emit_view_cell(nodes, slab, f, arr, pos)
	case .Date, .Time, .Timestamp, .Decimal:
		w := c_imp_fixed_width(f)
		cell_bytes := ([^]u8)(arr.buffers[1])[pos * i64(w):][:w]
		tmp_buf: [256]u8 = ---
		fl := 0
		fok := false
		kind := tape.Kind.String
		sp := u16(0)
		#partial switch f.kind {
		case .Date:
			if f.date_unit == .Day {
				days := i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(cell_bytes)))))
				fl, fok = spell.format_date_days(days, tmp_buf[:])
			} else {
				ms := i64(intrinsics.unaligned_load((^i64le)(raw_data(cell_bytes))))
				days := ms / 86_400_000
				if ms % 86_400_000 < 0 { days -= 1 }
				fl, fok = spell.format_date_days(days, tmp_buf[:])
			}
			sp = tape.date_bits(.Local_Date)
		case .Time:
			tv: i64
			if f.bit_width <= 32 {
				tv = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(cell_bytes)))))
			} else {
				tv = i64(intrinsics.unaligned_load((^i64le)(raw_data(cell_bytes))))
			}
			fl, fok = spell.format_time_of_day(tv, int(f.time_unit) * 3, false, tmp_buf[:])
			sp = tape.date_bits(.Local_Time)
		case .Timestamp:
			ts := i64(intrinsics.unaligned_load((^i64le)(raw_data(cell_bytes))))
			has_tz := len(f.timezone) > 0
			fl, fok = spell.format_timestamp(ts, int(f.time_unit) * 3, has_tz, tmp_buf[:])
			sp = tape.date_bits(.Datetime if has_tz else .Local_Datetime)
		case .Decimal:
			fl, fok = spell.format_decimal_bytes(cell_bytes, f.dec_scale, false, tmp_buf[:])
			kind = .Number
			sp = tape.BIN_NUM_TEXT | tape.BINARY_NUM_TEXT
		}
		if !fok {
			return fault_at(0, .Bad_Batch)
		}
		lo := c_imp_append_slab(slab, tmp_buf[:fl]) or_return
		return c_imp_push_node(nodes, {lo = lo, n = u32(fl), kind = kind, role = .Value, spelling = sp})
	case .List, .Large_List:
		lo_o, hi_o: i64
		if f.kind == .List {
			op := ([^]i32le)(arr.buffers[1])
			lo_o = i64(i32(intrinsics.unaligned_load(&op[pos])))
			hi_o = i64(i32(intrinsics.unaligned_load(&op[pos + 1])))
		} else {
			op := ([^]i64le)(arr.buffers[1])
			lo_o = i64(intrinsics.unaligned_load(&op[pos]))
			hi_o = i64(intrinsics.unaligned_load(&op[pos + 1]))
		}
		child_arr := arr.children[0]
		if lo_o < 0 || hi_o < lo_o || hi_o > child_arr.length || u64(hi_o - lo_o) > u64(max(u32)) {
			return fault_at(0, .Bad_Offsets)
		}
		arr_idx := len(nodes^)
		elem_n := u32(hi_o - lo_o)
		c_imp_push_node(nodes, {kind = .Array, role = .Value, spelling = u16(min(elem_n, u32(tape.MAX_CHILDREN)))}) or_return
		if elem_n >= u32(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = elem_n}) or_return
		}
		for ei := lo_o; ei < hi_o; ei += 1 {
			c_imp_emit_value(nodes, counts, slab, &f.children[0], child_arr, ei, depth + 1) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Fixed_Size_List:
		lsz := i64(f.bit_width)
		child_arr := arr.children[0]
		if lsz > 0 && (pos >= max(i64) / lsz || (pos + 1) * lsz > child_arr.length) {
			return fault_at(0, .Bad_Batch)
		}
		arr_idx := len(nodes^)
		elem_n := u32(lsz)
		c_imp_push_node(nodes, {kind = .Array, role = .Value, spelling = u16(min(elem_n, u32(tape.MAX_CHILDREN)))}) or_return
		if elem_n >= u32(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = elem_n}) or_return
		}
		base := pos * lsz
		for ei := base; ei < base + lsz; ei += 1 {
			c_imp_emit_value(nodes, counts, slab, &f.children[0], child_arr, ei, depth + 1) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Struct:
		obj_idx := len(nodes^)
		nch := u32(len(f.children))
		c_imp_push_node(nodes, {kind = .Object, role = .Value, spelling = u16(min(nch, u32(tape.MAX_CHILDREN)))}) or_return
		if nch >= u32(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(obj_idx), count = nch}) or_return
		}
		for &cf, ci in f.children {
			c_imp_push_node(nodes, {lo = cf.name_lo, n = cf.name_n, kind = .String, role = .Key}) or_return
			c_imp_emit_value(nodes, counts, slab, &cf, arr.children[ci], pos, depth + 1) or_return
		}
		nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
		return nil
	case .Map:
		op := ([^]i32le)(arr.buffers[1])
		lo_o := i64(i32(intrinsics.unaligned_load(&op[pos])))
		hi_o := i64(i32(intrinsics.unaligned_load(&op[pos + 1])))
		entries_arr := arr.children[0]
		if lo_o < 0 || hi_o < lo_o || hi_o > entries_arr.length || u64(hi_o - lo_o) > u64(max(u32)) {
			return fault_at(0, .Bad_Offsets)
		}
		entries_f := &f.children[0]
		key_f := &entries_f.children[0]
		val_f := &entries_f.children[1]
		elem_n := u32(hi_o - lo_o)
		if key_f.kind == .Utf8 || key_f.kind == .Large_Utf8 || key_f.kind == .Utf8_View {
			obj_idx := len(nodes^)
			c_imp_push_node(nodes, {kind = .Object, role = .Value, spelling = u16(min(elem_n, u32(tape.MAX_CHILDREN)))}) or_return
			if elem_n >= u32(tape.MAX_CHILDREN) {
				append(counts, tape.Child_Count{node = tape.Node_Index(obj_idx), count = elem_n}) or_return
			}
			for ei := lo_o; ei < hi_o; ei += 1 {
				epos := entries_arr.offset + ei
				if entries_arr.n_buffers > 0 && !c_bit_valid(entries_arr.buffers[0], epos) {
					return fault_at(0, .Bad_Batch)
				}
				k_idx := len(nodes^)
				c_imp_emit_value(nodes, counts, slab, key_f, entries_arr.children[0], epos, depth + 1) or_return
				nodes[k_idx].role = .Key
				nodes[k_idx].kind = .String
				c_imp_emit_value(nodes, counts, slab, val_f, entries_arr.children[1], epos, depth + 1) or_return
			}
			nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
			return nil
		}
		arr_idx := len(nodes^)
		c_imp_push_node(nodes, {kind = .Array, role = .Value, spelling = u16(min(elem_n, u32(tape.MAX_CHILDREN)))}) or_return
		if elem_n >= u32(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = elem_n}) or_return
		}
		for ei := lo_o; ei < hi_o; ei += 1 {
			c_imp_emit_value(nodes, counts, slab, entries_f, entries_arr, ei, depth + 1) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	}
	return fault_at(0, .Unsupported_Type)
}

// Imports an Arrow C Data Interface `C_Arrow_Schema` + `C_Arrow_Array` into an independent owned
// `tape.Document`. Does not consume or release `schema` or `array`.
@(require_results)
c_import_doc :: proc(
	schema: ^C_Arrow_Schema,
	array: ^C_Arrow_Array,
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if schema == nil || array == nil {
		return {}, tape.Bad_Option{"arrow"}
	}
	total_fields := 0
	has_dates := false
	root_f := parse_c_schema(schema, 1, &total_fields, &has_dates, allocator) or_return
	defer destroy_imp_field(&root_f, allocator)

	validate_c_array_tree(&root_f, array, 1) or_return

	if array.length > i64(max(int)) || u64(array.length) > u64(max(u32)) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}

	slab := make([dynamic]u8, 0, 256, allocator) or_return
	owns_slab := true
	defer if owns_slab { delete(slab) }
	c_imp_copy_names(&root_f, &slab) or_return

	init_cap := int(min(u64(array.length) * 2 + 1, u64(65_536)))
	nodes_dyn := make([dynamic]tape.Node, 0, max(init_cap, 16), allocator) or_return
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_dyn)

	nrows := u32(array.length)
	c_imp_push_node(&nodes_dyn, {kind = .Array, role = .Value, spelling = u16(min(nrows, u32(tape.MAX_CHILDREN)))}) or_return
	if nrows >= u32(tape.MAX_CHILDREN) {
		append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = nrows}) or_return
	}

	for r in 0 ..< array.length {
		c_imp_emit_value(&nodes_dyn, &counts_dyn, &slab, &root_f, array, r, 2) or_return
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))

	// Pack slab into an exact allocation owned by the returned `tape.Document`.
	slab_len := len(slab)
	exact := tape.alloc_exact(max(slab_len, 1), 8, allocator) or_return
	if slab_len > 0 {
		copy(exact, slab[:])
	}
	delete(slab)
	owns_slab = false
	backing := exact[:slab_len]
	owns_src := true
	defer if err != nil && owns_src && raw_data(backing) != nil {
		free(raw_data(backing), allocator)
	}

	flags := tape.Doc_Flags{.Owns_Src}
	present: tape.Facts
	set_doc_date_flags(&flags, &present, has_dates)
	return build.finish_dyn_doc(backing, &owns_src, u64(slab_len), flags, present, &FORMATS[.File], nodes_dyn[:], counts_dyn[:], .Last, 0, allocator)
}
