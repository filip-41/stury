// `simd` is unused when `kernel.NO_SIMD` is true, where string scans run byte loops.
#+vet !unused-imports
package dsv

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:simd"
import "core:slice"
import "core:strings"
import "core:time"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: an Odin value written as a delimited text by the plan a typed read of its type is made by, so the names,
// enums and `-` of the tags are the ones a read takes and `unmarshal` returns the value. Flat struct tables stream
// directly into `write.Out` through `typed.marshal_direct` + `Cell_Tables`; dynamic or heterogeneous shapes fall back to
// `Table_Writer`.

// Writes `value`, of a type the plan takes, as a delimited text of `spec` under `opts` in a buffer from `allocator` that the
// caller owns. `plan` is the plan of `T` that `plan_make` made, which a call that writes many values of one type makes
// once, else nil. A `Raw` member or a `time.Time` outside years 0 to 9999 is `Bad_Option` naming it, and a value with no
// delimited spelling, a null or a non-finite float, is `Refused`.
marshal :: proc(value: ^$T, spec := Spec.Csv, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run(value, T, spec, opts, plan, {}, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the text.
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Csv, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return Bad_Option{"sink"}
	}
	_, err := marshal_run(value, T, spec, opts, plan, sink, allocator)
	return err
}

@(private = "file")
DSV_SLOP :: 64
#assert(DSV_SLOP <= write.ROOM_MAX)

@(private = "file")
DSV_INLINE_STR_MAX :: 32

@(private = "file")
DSV_FLAT_STR_MAX :: 256

@(private = "file")
FLAT_MAX_COLS :: 64

@(private = "file")
Col_Kind :: enum u8 {
	Bool,
	I8,
	I16,
	I32,
	I64,
	U8,
	U16,
	U32,
	U64,
	F32,
	F64,
	String,
}

@(private = "file")
Col_Desc :: struct {
	name:   string,
	offset: uintptr,
	kind:   Col_Kind,
}

@(private = "file")
Flat_Spec :: struct {
	cols:      [FLAT_MAX_COLS]Col_Desc,
	width:     int,
	row_count: int,
	elem_size: uintptr,
	base_ptr:  uintptr,
	row_slop:  int,
}

@(private = "file")
TRUE_TEXT :: u32le('t') | u32le('r') << 8 | u32le('u') << 16 | u32le('e') << 24

@(private = "file")
FALSE_TEXT :: u64le('f') | u64le('a') << 8 | u64le('l') << 16 | u64le('s') << 24 | u64le('e') << 32

// Compile-time stop tables for `<= 32` B ASCII inline string writes under default delimiter and `!infer`.
// Marks spec-special bytes and all non-ASCII bytes (`0x80..0xFF`, which need UTF-8 validation and BOM checks).
@(private = "file", rodata)
CSV_FAST_STOP := [256]u8 {
	',' = 1, '"' = 1, '\r' = 1, '\n' = 1,
	0x80 ..= 0xFF = 1,
}

@(private = "file", rodata)
TSV_FAST_STOP := [256]u8 {
	'\t' = 1, '\\' = 1, '\r' = 1, '\n' = 1, 0 = 1,
	0x80 ..= 0xFF = 1,
}

@(private = "file", rodata)
PLAIN_FAST_STOP := [256]u8 {
	',' = 1, '\r' = 1, '\n' = 1,
	0x80 ..= 0xFF = 1,
}

@(private = "file")
Inline_Mode :: enum u8 {
	None,
	Csv,
	Tsv,
	Plain,
}

@(private = "file")
Fast_Dsv :: struct {
	out:            write.Out,
	d:              tape.Dsv_Options,
	cells:          Cells,
	tables:         Cell_Tables,
	oom_scratch:    [^]u8,
	col:            int,
	row_count:      int,
	started:        bool,
	header_refused: bool,
	sort_order:     []u32,
	sort_alloc:     runtime.Allocator,
}

@(private = "file")
Sort_Col :: struct {
	name: string,
	idx:  u32,
}

@(private)
marshal_run :: proc(value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, sink: io.Writer, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if u8(spec) > u8(max(Spec)) {
		return nil, tape.Bad_Option{"spec"}
	}
	cells, d, _, oerr := resolve_options(spec, opts, nil)
	if oerr != nil {
		return nil, oerr
	}
	if opts.node != tape.ROOT {
		return nil, tape.Bad_Option{"node"}
	}
	if opts.framing == .Seq || opts.framing > max(write.Record_Framing) {
		return nil, tape.Bad_Option{"framing"}
	}
	if opts.indent != 0 || opts.tab {
		return nil, tape.Bad_Option{"indent"}
	}
	if opts.ascii {
		return nil, tape.Bad_Option{"ascii"}
	}
	if opts.grow_header && len(opts.header) > 0 {
		return nil, tape.Bad_Option{"header"}
	}

	tables: Cell_Tables
	init_cell_tables(&tables, cells, d)
	if value != nil && !opts.grow_header && len(opts.header) == 0 && tables.typed_plain {
		flat: Flat_Spec
		if ok, perr := build_flat_spec(T, value, plan, opts, &flat); perr != nil {
			return nil, perr
		} else if ok {
			return marshal_flat_run(&flat, cells, d, &tables, opts, sink, allocator)
		}
		if row_count, est_row_bytes, ok := can_direct_marshal(T, value, d, opts); ok {
			return marshal_direct_run(value, T, cells, d, &tables, row_count, est_row_bytes, opts, plan, sink, allocator)
		}
	}
	return marshal_fallback(value, T, spec, opts, plan, sink, allocator)
}

@(private = "file", cold)
marshal_fallback :: proc(value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, sink: io.Writer, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	w: Writer
	writer_start(&w, spec, opts, sink, allocator) or_return
	werr, perr := typed.marshal(value, T, TAG, plan, &w, token, allocator)
	if werr != nil || perr != nil {
		writer_drop(&w)
		return nil, werr if werr != nil else write.typed_error(perr)
	}
	return writer_end(&w)
}

// Reports whether `T` is a flat struct or list of flat structs eligible for direct row emission without `Table_Writer`.
@(private = "file")
can_direct_marshal :: proc(T: typeid, value: rawptr, d: tape.Dsv_Options, opts: Write_Options) -> (row_count: int, est_row_bytes: int, ok: bool) {
	ti := type_info_of(T)
	if ti == nil {
		return 0, 0, false
	}
	base := runtime.type_info_base(ti)
	elem_ti := ti
	is_list := false
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Slice:
		elem_ti = v.elem
		row_count = (^runtime.Raw_Slice)(value).len
		is_list = true
	case ^runtime.Type_Info_Dynamic_Array:
		elem_ti = v.elem
		row_count = (^runtime.Raw_Dynamic_Array)(value).len
		is_list = true
	case ^runtime.Type_Info_Array:
		elem_ti = v.elem
		row_count = v.count
		is_list = true
	case ^runtime.Type_Info_Struct:
		row_count = 1
	case:
		return 0, 0, false
	}
	// Under `.Lines` framing, a top-level list would wrap the whole list as one row and be refused as `.Not_A_Table`.
	if opts.framing == .Lines && is_list {
		return 0, 0, false
	}
	st, is_struct := runtime.type_info_base(elem_ti).variant.(^runtime.Type_Info_Struct)
	if !is_struct || st.field_count == 0 {
		return 0, 0, false
	}
	width := 0
	has_nullable := false
	for i in 0 ..< int(st.field_count) {
		if st.usings[i] {
			return 0, 0, false
		}
		tag := st.tags[i]
		if tag != "" {
			if tag_skips_field(tag) {
				continue
			}
			if strings.contains(tag, "omitempty") || strings.contains(tag, "omitunset") {
				return 0, 0, false
			}
		}
		ft := st.types[i]
		nullable, est_bytes, sok := is_direct_scalar(ft, d.delimiter)
		if !sok {
			return 0, 0, false
		}
		has_nullable ||= nullable
		width += 1
		est_row_bytes += est_bytes + 1
	}
	if width == 0 || (width == 1 && has_nullable) {
		return 0, 0, false
	}
	return row_count, est_row_bytes, true
}

@(private = "file")
tag_skips_field :: proc "contextless" (tag: string) -> bool {
	if v, ok := tag_lookup(tag, TAG); ok {
		return v == "-"
	}
	if v, ok := tag_lookup(tag, "stury"); ok {
		return v == "-"
	}
	return false
}

@(private = "file")
tag_lookup :: proc "contextless" (tag, key: string) -> (string, bool) {
	s := tag
	for len(s) > 0 {
		i := 0
		for i < len(s) && s[i] == ' ' {
			i += 1
		}
		s = s[i:]
		if len(s) == 0 {
			break
		}
		i = 0
		for i < len(s) && s[i] > ' ' && s[i] != ':' && s[i] != '"' && s[i] != 0x7f {
			i += 1
		}
		if i == 0 || i + 1 >= len(s) || s[i] != ':' || s[i + 1] != '"' {
			break
		}
		name := s[:i]
		s = s[i + 2:]
		i = 0
		for i < len(s) && s[i] != '"' {
			if s[i] == '\\' {
				i += 1
			}
			i += 1
		}
		if i >= len(s) {
			break
		}
		val := s[:i]
		s = s[i + 1:]
		if name == key {
			return val, true
		}
	}
	return "", false
}

// Reports whether `ti` is a scalar (or `Maybe`/`^` wrapper over a scalar) that direct DSV marshaling spells cleanly,
// along with a rough per-cell byte estimate for sizing the initial output buffer.
@(private = "file")
is_direct_scalar :: proc(ti: ^runtime.Type_Info, delim: u8) -> (nullable: bool, est_bytes: int, ok: bool) {
	cur := ti
	for _ in 0 ..< 8 {
		if cur == nil {
			return false, 0, false
		}
		if cur.id == typeid_of(typed.Raw) {
			return false, 0, false
		}
		if cur.id == typeid_of(time.Time) {
			if delim == ':' || delim == 'T' || delim == 'Z' {
				return false, 0, false
			}
			return nullable, 20, true
		}
		base := runtime.type_info_base(cur)
		#partial switch v in base.variant {
		case ^runtime.Type_Info_String:
			return nullable, 8, !v.is_cstring
		case ^runtime.Type_Info_Boolean:
			return nullable, 5, true
		case ^runtime.Type_Info_Integer:
			est := 8 if base.size == 8 else 4
			return nullable, est, base.size <= 8 && v.endianness == .Platform
		case ^runtime.Type_Info_Float:
			est := 8 if base.size == 8 else 6
			return nullable, est, (base.size == 4 || base.size == 8) && v.endianness == .Platform
		case ^runtime.Type_Info_Enum:
			return nullable, 6, base.size <= 8
		case ^runtime.Type_Info_Pointer:
			if v.elem == nil {
				return false, 0, false
			}
			nullable = true
			cur = v.elem
		case ^runtime.Type_Info_Union:
			if len(v.variants) == 1 && !v.no_nil {
				nullable = true
				cur = v.variants[0]
				continue
			}
			return false, 0, false
		case:
			return false, 0, false
		}
	}
	return false, 0, false
}

@(private = "file")
resolve_inline_mode :: #force_inline proc "contextless" (cells: Cells, d: tape.Dsv_Options) -> Inline_Mode {
	if !d.infer {
		switch cells {
		case .Quoted:
			if d.delimiter == ',' {
				return .Csv
			}
		case .Escaped:
			if d.delimiter == '\t' {
				return .Tsv
			}
		case .Bare:
			if d.delimiter == ',' {
				return .Plain
			}
		}
	}
	return .None
}

@(private = "file")
flat_col_kind :: proc "contextless" (ti: ^runtime.Type_Info) -> (kind: Col_Kind, slop: int, ok: bool) {
	if ti == nil || ti.id == typeid_of(typed.Raw) || ti.id == typeid_of(time.Time) {
		return {}, 0, false
	}
	base := runtime.type_info_base(ti)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_String:
		if v.is_cstring || base.size != size_of(string) {
			return {}, 0, false
		}
		return .String, 0, true
	case ^runtime.Type_Info_Boolean:
		if base.size != 1 {
			return {}, 0, false
		}
		return .Bool, 8, true
	case ^runtime.Type_Info_Integer:
		if v.endianness != .Platform {
			return {}, 0, false
		}
		if v.signed {
			switch base.size {
			case 1: return .I8, 24, true
			case 2: return .I16, 24, true
			case 4: return .I32, 24, true
			case 8: return .I64, 24, true
			}
		} else {
			switch base.size {
			case 1: return .U8, 24, true
			case 2: return .U16, 24, true
			case 4: return .U32, 24, true
			case 8: return .U64, 24, true
			}
		}
	case ^runtime.Type_Info_Float:
		if v.endianness != .Platform {
			return {}, 0, false
		}
		switch base.size {
		case 4: return .F32, 32, true
		case 8: return .F64, 32, true
		}
	}
	return {}, 0, false
}

// Compiles a flat struct (or list of flat structs) into `spec` for direct row emission without `Direct_Frame`
// overhead. Returns `(false, nil)` to fall back to `marshal_direct_run` for nullable/enum/time/complex fields,
// or `(false, Bad_Option{"plan"})` when an explicit `plan` does not match `T`.
@(private = "file")
build_flat_spec :: proc(T: typeid, value: rawptr, plan: ^Plan, opts: Write_Options, spec: ^Flat_Spec) -> (ok: bool, err: Write_Error) #no_bounds_check {
	ti := type_info_of(T)
	if ti == nil {
		return false, nil
	}
	if plan != nil {
		if plan.type != T || plan.tag != TAG || plan.root == nil {
			return false, tape.Bad_Option{"plan"}
		}
	}
	base := runtime.type_info_base(ti)
	elem_ti := ti
	is_list := false
	base_ptr: uintptr
	row_count: int
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Slice:
		elem_ti = v.elem
		rs := (^runtime.Raw_Slice)(value)
		base_ptr, row_count, is_list = uintptr(rs.data), rs.len, true
	case ^runtime.Type_Info_Dynamic_Array:
		elem_ti = v.elem
		rd := (^runtime.Raw_Dynamic_Array)(value)
		base_ptr, row_count, is_list = uintptr(rd.data), rd.len, true
	case ^runtime.Type_Info_Array:
		elem_ti = v.elem
		base_ptr, row_count, is_list = uintptr(value), v.count, true
	case ^runtime.Type_Info_Struct:
		base_ptr, row_count = uintptr(value), 1
	case:
		return false, nil
	}
	if opts.framing == .Lines && is_list {
		return false, nil
	}
	st, is_struct := runtime.type_info_base(elem_ti).variant.(^runtime.Type_Info_Struct)
	if !is_struct || st.field_count == 0 {
		return false, nil
	}
	width := 0
	scalar_slop := 0
	for i in 0 ..< int(st.field_count) {
		if st.usings[i] {
			return false, nil
		}
		tag := st.tags[i]
		name := st.names[i]
		if tag != "" {
			if tv, found := tag_lookup(tag, TAG); found {
				if tv == "-" {
					continue
				}
				if plan == nil {
					if strings.contains_any(tv, ",\\") {
						return false, nil
					}
					if tv != "" {
						name = tv
					}
				} else if strings.contains(tv, "omitempty") || strings.contains(tv, "omitunset") {
					return false, nil
				}
			} else if sv, sfound := tag_lookup(tag, "stury"); sfound {
				if sv == "-" {
					continue
				}
				if plan == nil {
					if strings.contains_any(sv, ",\\") {
						return false, nil
					}
					if sv != "" {
						name = sv
					}
				} else if strings.contains(sv, "omitempty") || strings.contains(sv, "omitunset") {
					return false, nil
				}
			}
		}
		if width >= FLAT_MAX_COLS {
			return false, nil
		}
		kind, slop, kok := flat_col_kind(st.types[i])
		if !kok {
			return false, nil
		}
		spec.cols[width] = {name = name, offset = st.offsets[i], kind = kind}
		width += 1
		scalar_slop += slop
	}
	if width == 0 {
		return false, nil
	}
	if plan != nil {
		// Copy the plan's resolved/renamed header names so `Plan_Options.rename` and escaped tags match identically.
		Name_Ctx :: struct {
			cols:  []Col_Desc,
			done:  bool,
			match: bool,
		}
		ncx := Name_Ctx{cols = spec.cols[:width]}
		_ = typed.plan_for_each_struct(plan, &ncx, proc(ctx: ^Name_Ctx, pl: ^Plan, pst: typed.Plan_Struct, struct_id: u32, count: int) -> runtime.Allocator_Error {
			_ = struct_id
			if ctx.done {
				return nil
			}
			ctx.done = true
			if count != len(ctx.cols) {
				return nil
			}
			for i in 0 ..< count {
				_, mname := typed.struct_member_info(pl, pst, i)
				ctx.cols[i].name = mname
			}
			ctx.match = true
			return nil
		})
		if !ncx.match {
			return false, nil
		}
	} else {
		for i in 0 ..< width {
			for j in i + 1 ..< width {
				if spec.cols[i].name == spec.cols[j].name {
					return false, nil
				}
			}
		}
	}
	if opts.sort_keys {
		slice.stable_sort_by(spec.cols[:width], proc(a, b: Col_Desc) -> bool { return a.name < b.name })
	}
	spec.width = width
	spec.row_count = row_count
	spec.elem_size = uintptr(elem_ti.size)
	spec.base_ptr = base_ptr
	spec.row_slop = max(scalar_slop + width + 18, DSV_SLOP)
	return true, nil
}

// Samples up to 32 rows of `spec` with exact scalar lengths to size the initial output buffer (~1.08x average).
@(private = "file")
estimate_flat_hint :: proc "contextless" (spec: ^Flat_Spec, no_header: bool) -> int #no_bounds_check {
	if spec.row_count <= 0 {
		return 0
	}
	cols := spec.cols[:spec.width]
	hdr_bytes := 0
	if !no_header {
		for c in cols {
			hdr_bytes += len(c.name) + 1
		}
		hdr_bytes += 2
	}
	sample_n := min(spec.row_count, 32)
	sample_bytes := 0
	row_ptr := spec.base_ptr
	tmp: [32]u8 = ---
	for _ in 0 ..< sample_n {
		sample_bytes += spec.width
		for col in cols {
			fptr := rawptr(row_ptr + col.offset)
			switch col.kind {
			case .String:
				s := (^string)(fptr)^
				sample_bytes += len(s) + 3
			case .Bool:
				sample_bytes += 4 if (^bool)(fptr)^ else 5
			case .I8:
				sample_bytes += spell.put_i64(&tmp[0], i64((^i8)(fptr)^))
			case .I16:
				sample_bytes += spell.put_i64(&tmp[0], i64((^i16)(fptr)^))
			case .I32:
				sample_bytes += spell.put_i64(&tmp[0], i64((^i32)(fptr)^))
			case .I64:
				sample_bytes += spell.put_i64(&tmp[0], (^i64)(fptr)^)
			case .U8:
				sample_bytes += spell.put_u64(&tmp[0], u64((^u8)(fptr)^))
			case .U16:
				sample_bytes += spell.put_u64(&tmp[0], u64((^u16)(fptr)^))
			case .U32:
				sample_bytes += spell.put_u64(&tmp[0], u64((^u32)(fptr)^))
			case .U64:
				sample_bytes += spell.put_u64(&tmp[0], (^u64)(fptr)^)
			case .F32:
				n, _ := spell.put_f32(&tmp[0], (^f32)(fptr)^)
				sample_bytes += n
			case .F64:
				n, _ := spell.put_f64(&tmp[0], (^f64)(fptr)^)
				sample_bytes += n
			}
		}
		row_ptr += spec.elem_size
	}
	avg_row := (sample_bytes + sample_n - 1) / sample_n
	est_row := avg_row + avg_row / 12 + 2
	if u64(spec.row_count) > u64(max(int) / 2) / u64(max(est_row, 1)) {
		return 0
	}
	return hdr_bytes + spec.row_count * est_row + spec.row_slop
}

when !kernel.NO_SIMD {
	@(private = "file")
	dsv_dirty16 :: #force_inline proc "contextless" (v: #simd[16]u8, $MODE: Inline_Mode) -> bool {
		V :: #simd[16]u8
		when MODE == .Csv {
			sp := simd.lanes_eq(v, V(',')) | simd.lanes_eq(v, V('"')) | simd.lanes_eq(v, V('\r')) | simd.lanes_eq(v, V('\n'))
		} else when MODE == .Tsv {
			sp := simd.lanes_eq(v, V('\t')) | simd.lanes_eq(v, V('\\')) | simd.lanes_eq(v, V('\r')) | simd.lanes_eq(v, V('\n')) | simd.lanes_eq(v, V(0))
		} else {
			sp := simd.lanes_eq(v, V(',')) | simd.lanes_eq(v, V('\r')) | simd.lanes_eq(v, V('\n'))
		}
		// High bit of `v` itself flags any non-ASCII byte (>= 0x80) alongside `sp`'s 0xFF lanes.
		return kernel.any_lane16(v | sp)
	}
}

// Copies clean ASCII `s` (`1 <= len(s) <= MAX_LEN`) directly at `p` using 16-byte SIMD chunks; returns bytes written
// (> 0) or 0 to delegate. Caller guarantees `>= max(len(s), 16)` writable bytes at `p`.
@(private = "file")
put_dsv_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string, $MODE: Inline_Mode, $MAX_LEN: int) -> int #no_bounds_check {
	when MODE == .None {
		return 0
	} else {
		n := len(s)
		if n == 0 || n > MAX_LEN {
			return 0
		}
		src := raw_data(s)
		when !kernel.NO_SIMD {
			V :: #simd[16]u8
			if n < 16 {
				v, live, ok := kernel.head16(src, n)
				if ok {
					v = simd.select(simd.lanes_ne(live, V(0)), v, V('a'))
					if !dsv_dirty16(v, MODE) {
						kernel.store16(p, v)
						return n
					}
					return 0
				}
			} else if n <= 32 {
				v0 := kernel.load16(src)
				v1 := kernel.load16(src[n - 16:])
				if !dsv_dirty16(v0, MODE) && !dsv_dirty16(v1, MODE) {
					kernel.store16(p, v0)
					kernel.store16(p[n - 16:], v1)
					return n
				}
				return 0
			} else {
				i := 0
				for ; i + 16 < n; i += 16 {
					v := kernel.load16(src[i:])
					if dsv_dirty16(v, MODE) {
						return 0
					}
					kernel.store16(p[i:], v)
				}
				v := kernel.load16(src[n - 16:])
				if dsv_dirty16(v, MODE) {
					return 0
				}
				kernel.store16(p[n - 16:], v)
				return n
			}
		}
		when MODE == .Csv {
			stop := &CSV_FAST_STOP
		} else when MODE == .Tsv {
			stop := &TSV_FAST_STOP
		} else {
			stop := &PLAIN_FAST_STOP
		}
		for i in 0 ..< n {
			c := src[i]
			if stop[c] != 0 {
				return 0
			}
			p[i] = c
		}
		return n
	}
}

// Single-pass SIMD copy + ASCII/UTF-8 check + quote-doubling for default CSV strings (`!infer && comment == 0`).
@(private = "file")
dsv_put_string_fused_csv :: #force_inline proc(out: ^write.Out, tables: ^Cell_Tables, d: tape.Dsv_Options, s: string, col: int, started: bool) -> bool #no_bounds_check {
	n := len(s)
	if n == 0 {
		if dst := write.room(out, 2); dst != nil {
			dst[0], dst[1] = '"', '"'
			out.cursor += 2
		}
		return true
	}
	if n > 1024 {
		return dsv_put_cell_out(out, tables, .Quoted, d, s, col, started, 0)
	}
	need := 2 * n + 18
	dst: [^]u8
	if intrinsics.expect(out.err == nil && out.size - out.cursor >= need, true) {
		dst = out.buf[out.cursor:]
	} else {
		dst = write.room(out, need)
		if intrinsics.expect(dst == nil, false) {
			return true
		}
	}
	b := transmute([]u8)s
	src := raw_data(s)
	wp := dst[1:]
	needs_quote := col == 0 && !started && spell.bom_length(b) > 0
	has_non_ascii := false
	i := 0
	when !kernel.NO_SIMD {
		V :: #simd[16]u8
		q_v, c_v, r_v, n_v := V('"'), V(','), V('\r'), V('\n')
		hi_acc, sp_acc: V
		for ; i + 16 <= n; i += 16 {
			v := kernel.load16(src[i:])
			hi_acc |= v
			qm := simd.lanes_eq(v, q_v)
			if intrinsics.expect(!kernel.any_lane16(qm), true) {
				kernel.store16(wp, v)
				wp = wp[16:]
				sp_acc |= simd.lanes_eq(v, c_v) | simd.lanes_eq(v, r_v) | simd.lanes_eq(v, n_v)
			} else {
				needs_quote = true
				for k in 0 ..< 16 {
					ch := src[i + k]
					wp[0] = ch
					wp = wp[1:]
					if ch == '"' {
						wp[0] = '"'
						wp = wp[1:]
					}
				}
			}
		}
		if !kernel.is_ascii16(hi_acc) {
			has_non_ascii = true
		}
		if !needs_quote && kernel.any_lane16(sp_acc) {
			needs_quote = true
		}
	}
	for ; i < n; i += 1 {
		ch := src[i]
		if ch >= 0x80 {
			has_non_ascii = true
		}
		wp[0] = ch
		wp = wp[1:]
		if ch == '"' {
			needs_quote = true
			wp[0] = '"'
			wp = wp[1:]
		} else if ch == ',' || ch == '\r' || ch == '\n' {
			needs_quote = true
		}
	}
	if has_non_ascii {
		if _, valid := kernel.utf8_valid_fast(b); !valid {
			return false
		}
	}
	if needs_quote {
		dst[0] = '"'
		wp[0] = '"'
		out.cursor += int(intrinsics.ptr_sub(wp, dst)) + 1
	} else {
		intrinsics.mem_copy(dst, dst[1:], n)
		out.cursor += n
	}
	return true
}

@(private = "file", cold)
dsv_grow_flat :: #force_no_inline proc(out: ^write.Out, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(out, need)
	if intrinsics.expect(q == nil, false) {
		return nil, nil, nil
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private = "file", cold)
dsv_put_string_flat_cold :: #force_no_inline proc(
	out: ^write.Out, tables: ^Cell_Tables, cells: Cells, d: tape.Dsv_Options,
	buf, p: [^]u8, s: string, col: int, started: bool, slop: int, $MODE: Inline_Mode,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	ok: bool
	when MODE == .Csv {
		ok = dsv_put_string_fused_csv(out, tables, d, s, col, started)
	} else {
		ok = dsv_put_cell_out(out, tables, cells, d, s, col, started, 0)
	}
	if !ok {
		return nil, nil, nil, false
	}
	if out.err != nil {
		return nil, nil, nil, true
	}
	if out.size - out.cursor < slop {
		if write.room(out, slop) == nil {
			return nil, nil, nil, true
		}
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}

@(private = "file")
marshal_flat_run :: proc(
	spec: ^Flat_Spec, cells: Cells, d: tape.Dsv_Options, tables: ^Cell_Tables,
	opts: Write_Options, sink: io.Writer, allocator: runtime.Allocator,
) -> (text: []u8, err: Write_Error) {
	_ = opts
	out: write.Out
	hint := estimate_flat_hint(spec, d.no_header) if sink.procedure == nil else 0
	if e := write.out_start(&out, allocator, sink, hint); e != nil {
		if hint <= write.ROOM_MAX {
			return nil, e
		}
		if e2 := write.out_start(&out, allocator, sink, 0); e2 != nil {
			return nil, e2
		}
	}
	mode := resolve_inline_mode(cells, d)
	ok: bool
	switch mode {
	case .Csv:
		if d.crlf {
			ok = marshal_flat_emit(&out, tables, cells, d, spec, .Csv, ',', true)
		} else {
			ok = marshal_flat_emit(&out, tables, cells, d, spec, .Csv, ',', false)
		}
	case .Tsv:
		if d.crlf {
			ok = marshal_flat_emit(&out, tables, cells, d, spec, .Tsv, '\t', true)
		} else {
			ok = marshal_flat_emit(&out, tables, cells, d, spec, .Tsv, '\t', false)
		}
	case .Plain:
		if d.crlf {
			ok = marshal_flat_emit(&out, tables, cells, d, spec, .Plain, ',', true)
		} else {
			ok = marshal_flat_emit(&out, tables, cells, d, spec, .Plain, ',', false)
		}
	case .None:
		if d.crlf {
			ok = marshal_flat_emit(&out, tables, cells, d, spec, .None, 0, true)
		} else {
			ok = marshal_flat_emit(&out, tables, cells, d, spec, .None, 0, false)
		}
	}
	if out.err != nil {
		e := out.err
		write.out_drop(&out)
		return nil, e
	}
	if !ok {
		write.out_drop(&out)
		return nil, write.Refused{0, .No_Spelling}
	}
	return write.out_finish(&out)
}

@(private = "file")
marshal_flat_emit :: #force_no_inline proc(
	out: ^write.Out, tables: ^Cell_Tables, cells: Cells, d: tape.Dsv_Options,
	spec: ^Flat_Spec, $MODE: Inline_Mode, $DELIM: u8, $CRLF: bool,
) -> bool #no_bounds_check {
	cols := spec.cols[:spec.width]
	width := spec.width
	row_slop := spec.row_slop
	delim := DELIM when DELIM != 0 else d.delimiter
	started := !d.no_header
	if spec.row_count > 0 && !d.no_header {
		for c, ci in cols {
			if ci > 0 {
				write.put_byte(out, delim)
			}
			if !dsv_put_cell_out(out, tables, cells, d, c.name, ci, false, width) {
				return false
			}
			if intrinsics.expect(out.err != nil, false) {
				return true
			}
		}
		dsv_put_line_end_out(out, CRLF)
		if intrinsics.expect(out.err != nil, false) {
			return true
		}
	}
	if spec.row_count == 0 {
		return true
	}
	if out.size - out.cursor < row_slop {
		if write.room(out, row_slop) == nil {
			return true
		}
	}
	buf := out.buf
	p := buf[out.cursor:]
	limit := buf[out.size - row_slop:]
	row_ptr := spec.base_ptr
	stride := spec.elem_size
	for row_idx in 0 ..< spec.row_count {
		if intrinsics.expect(uintptr(p) > uintptr(limit), false) {
			buf, p, limit = dsv_grow_flat(out, buf, p, row_slop, row_slop)
			if intrinsics.expect(buf == nil, false) {
				return true
			}
		}
		for col, ci in cols {
			fptr := rawptr(row_ptr + col.offset)
			switch col.kind {
			case .I64:
				p = p[spell.put_i64(p, (^i64)(fptr)^):]
			case .F64:
				n, ok := spell.put_f64(p, (^f64)(fptr)^)
				if intrinsics.expect(!ok, false) {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return false
				}
				p = p[n:]
			case .String:
				s := (^string)(fptr)^
				wrote := 0
				when MODE != .None {
					n := len(s)
					when MODE == .Csv {
						if n == 0 && uintptr(p) + 2 <= uintptr(limit) {
							p[0], p[1] = '"', '"'
							wrote = 2
						}
					}
					if wrote == 0 && n > 0 && n <= DSV_FLAT_STR_MAX && uintptr(p) + uintptr(n) <= uintptr(limit) {
						wrote = put_dsv_string_inline(p, s, MODE, DSV_FLAT_STR_MAX)
					}
				}
				if wrote > 0 {
					p = p[wrote:]
				} else {
					ok: bool
					buf, p, limit, ok = dsv_put_string_flat_cold(out, tables, cells, d, buf, p, s, ci, started || row_idx > 0, row_slop, MODE)
					if intrinsics.expect(!ok, false) {
						return false
					}
					if intrinsics.expect(buf == nil, false) {
						return true
					}
				}
			case .I32:
				p = p[spell.put_i64(p, i64((^i32)(fptr)^)):]
			case .Bool:
				p = dsv_put_bool(p, (^bool)(fptr)^)
			case .U64:
				p = p[spell.put_u64(p, (^u64)(fptr)^):]
			case .U32:
				p = p[spell.put_u64(p, u64((^u32)(fptr)^)):]
			case .F32:
				n, ok := spell.put_f32(p, (^f32)(fptr)^)
				if intrinsics.expect(!ok, false) {
					out.cursor = int(intrinsics.ptr_sub(p, buf))
					return false
				}
				p = p[n:]
			case .I16:
				p = p[spell.put_i64(p, i64((^i16)(fptr)^)):]
			case .I8:
				p = p[spell.put_i64(p, i64((^i8)(fptr)^)):]
			case .U16:
				p = p[spell.put_u64(p, u64((^u16)(fptr)^)):]
			case .U8:
				p = p[spell.put_u64(p, u64((^u8)(fptr)^)):]
			}
			p[0] = delim
			p = p[1:]
		}
		when CRLF {
			p[-1] = '\r'
			p[0] = '\n'
			p = p[1:]
		} else {
			p[-1] = '\n'
		}
		row_ptr += stride
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	return true
}

@(private = "file")
marshal_direct_run :: proc(
	value: rawptr, T: typeid, cells: Cells, d: tape.Dsv_Options, tables: ^Cell_Tables,
	row_count: int, est_row_bytes: int, opts: Write_Options, plan: ^Plan, sink: io.Writer, allocator: runtime.Allocator,
) -> (text: []u8, err: Write_Error) {
	fd := Fast_Dsv{
		d         = d,
		cells     = cells,
		tables    = tables^,
		row_count = row_count,
	}
	oom_buf: [DSV_SLOP]u8 = ---
	fd.oom_scratch = &oom_buf[0]
	defer fd.oom_scratch = nil
	hint := 0
	if sink.procedure == nil && row_count > 0 && est_row_bytes > 0 {
		if u64(row_count) <= u64(max(int) / 2) / u64(est_row_bytes) {
			hint = row_count * est_row_bytes + write.ROOM_MAX
		}
	}
	if e := write.out_start(&fd.out, allocator, sink, hint); e != nil {
		if hint <= write.ROOM_MAX {
			return nil, e
		}
		if e2 := write.out_start(&fd.out, allocator, sink, 0); e2 != nil {
			return nil, e2
		}
	}
	scratch := context.allocator
	if scratch.procedure == nil {
		scratch = allocator
	}
	mode := resolve_inline_mode(cells, d)
	refusal: typed.Marshal_Refusal
	terr: tape.Error
	if opts.sort_keys {
		refusal, terr = marshal_direct_mode(&fd, value, T, plan, mode, true, scratch)
	} else {
		refusal, terr = marshal_direct_mode(&fd, value, T, plan, mode, false, scratch)
	}
	if fd.out.err != nil {
		e := fd.out.err
		write.out_drop(&fd.out)
		return nil, e
	}
	if terr != nil {
		write.out_drop(&fd.out)
		return nil, write.typed_error(terr)
	}
	if refusal != .None || fd.header_refused {
		write.out_drop(&fd.out)
		why := write.Refusal.No_Spelling if refusal == .No_Spelling || fd.header_refused else write.Refusal.Malformed
		return nil, write.Refused{0, why}
	}
	return write.out_finish(&fd.out)
}

@(private = "file")
marshal_direct_mode :: #force_inline proc(
	fd: ^Fast_Dsv, value: rawptr, T: typeid, plan: ^Plan,
	mode: Inline_Mode, $SORT_KEYS: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	switch mode {
	case .Csv:   return marshal_direct_emit(fd, value, T, plan, .Csv, SORT_KEYS, allocator)
	case .Tsv:   return marshal_direct_emit(fd, value, T, plan, .Tsv, SORT_KEYS, allocator)
	case .Plain: return marshal_direct_emit(fd, value, T, plan, .Plain, SORT_KEYS, allocator)
	case .None:  return marshal_direct_emit(fd, value, T, plan, .None, SORT_KEYS, allocator)
	}
	return marshal_direct_emit(fd, value, T, plan, .None, SORT_KEYS, allocator)
}

@(private = "file")
marshal_direct_emit :: #force_no_inline proc(
	fd: ^Fast_Dsv, value: rawptr, T: typeid, plan: ^Plan,
	$MODE: Inline_Mode, $SORT_KEYS: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	ORDER :: typed.Key_Order.Text when SORT_KEYS else typed.Key_Order.None

	put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
		return put_dsv_string_inline(p, s, MODE, DSV_INLINE_STR_MAX)
	}

	prep_plan :: proc(w: ^Fast_Dsv, pl: ^Plan, alloc: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
		Ctx :: struct {
			w:     ^Fast_Dsv,
			alloc: runtime.Allocator,
			done:  bool,
		}
		on_struct :: proc(ctx: ^Ctx, pl: ^Plan, st: typed.Plan_Struct, struct_id: u32, count: int) -> runtime.Allocator_Error {
			_ = struct_id
			if ctx.done || count == 0 {
				return nil
			}
			ctx.done = true
			w := ctx.w
			when SORT_KEYS {
				cols := make([]Sort_Col, count, ctx.alloc) or_return
				defer delete(cols, ctx.alloc)
				for i in 0 ..< count {
					_, name := typed.struct_member_info(pl, st, i)
					cols[i] = {name = name, idx = u32(i)}
				}
				slice.stable_sort_by(cols, proc(a, b: Sort_Col) -> bool { return a.name < b.name })
				order := make([]u32, count, ctx.alloc) or_return
				for c, i in cols {
					order[i] = c.idx
				}
				w.sort_order = order
				w.sort_alloc = ctx.alloc
				if w.row_count > 0 && !w.d.no_header {
					for c, i in cols {
						if i > 0 {
							write.put_byte(&w.out, w.d.delimiter)
						}
						if !dsv_put_cell_out(&w.out, &w.tables, w.cells, w.d, c.name, i, false, count) {
							w.header_refused = true
							return nil
						}
					}
					dsv_put_line_end_out(&w.out, w.d.crlf)
					w.started = true
				}
			} else {
				if w.row_count > 0 && !w.d.no_header {
					for i in 0 ..< count {
						_, name := typed.struct_member_info(pl, st, i)
						if i > 0 {
							write.put_byte(&w.out, w.d.delimiter)
						}
						if !dsv_put_cell_out(&w.out, &w.tables, w.cells, w.d, name, i, false, count) {
							w.header_refused = true
							return nil
						}
					}
					dsv_put_line_end_out(&w.out, w.d.crlf)
					w.started = true
				}
			}
			return nil
		}
		cx := Ctx{w = w, alloc = alloc}
		if err := typed.plan_for_each_struct(pl, &cx, on_struct); err != nil {
			return {}, nil, err
		}
		return {}, raw_data(w.sort_order), nil
	}

	unprep_plan :: proc(w: ^Fast_Dsv) {
		if len(w.sort_order) > 0 {
			delete(w.sort_order, w.sort_alloc)
			w.sort_order = nil
		}
	}

	struct_order_base :: #force_inline proc "contextless" (_: struct{}, _: u32) -> u32 {
		return 0
	}

	put_member_key :: #force_inline proc(w: ^Fast_Dsv, _: struct{}, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_, _, _ = depth, name, member_id
		col := int(aux^)
		w.col = col
		aux^ = u32(col + 1)
		if col == 0 {
			if intrinsics.expect(w.header_refused, false) {
				return buf, p, limit, false
			}
			return buf, p, limit, true
		}
		p[0] = w.d.delimiter
		return buf, p[1:], limit, true
	}

	close_container :: #force_inline proc(w: ^Fast_Dsv, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_, _ = aux, depth
		if !is_obj {
			return buf, p, limit
		}
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = dsv_grow(w, buf, p, DSV_SLOP, DSV_SLOP)
		}
		w.started = true
		if w.d.crlf {
			p[0], p[1] = '\r', '\n'
			return buf, p[2:], limit
		}
		p[0] = '\n'
		return buf, p[1:], limit
	}

	put_sep :: #force_inline proc(w: ^Fast_Dsv, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_, _, _ = w, aux, depth
		return buf, p, limit, false
	}

	put_key_lead :: #force_inline proc(w: ^Fast_Dsv, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_, _, _ = w, aux, depth
		return buf, p, limit, false
	}

	put_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 {
		return p
	}

	put_fast_key :: #force_inline proc(w: ^Fast_Dsv, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) {
		_, _, _, _, _ = w, aux, depth, src, size
		return buf, p, limit
	}

	noop_make_sort_key :: #force_inline proc "contextless" (_: typed.Direct_Key) -> (struct{}, bool) {
		return {}, true
	}

	noop_sort_key_less :: #force_inline proc "contextless" (_, _: ^struct{}) -> bool {
		return false
	}

	noop_put_sort_key :: #force_inline proc(w: ^Fast_Dsv, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^struct{}) -> ([^]u8, [^]u8, [^]u8, bool) {
		_, _, _, _ = w, aux, depth, k
		return buf, p, limit, true
	}

	return typed.marshal_direct(
		value, T, TAG, plan, fd,
		DSV_SLOP, ORDER, false, false, true,
		dsv_buf_state, dsv_sync_cursor, dsv_grow, dsv_has_err,
		dsv_put_null, dsv_put_bool, dsv_put_i64, dsv_put_f64, dsv_put_rare,
		put_string_inline, dsv_put_string_sync,
		dsv_open_container, close_container, put_sep, put_key_lead, put_key_after,
		put_fast_key, put_member_key,
		prep_plan, unprep_plan, struct_order_base,
		noop_make_sort_key, noop_sort_key_less, noop_put_sort_key,
		allocator,
	)
}

@(private = "file")
dsv_buf_state :: #force_inline proc "contextless" (w: ^Fast_Dsv, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	out := &w.out
	if intrinsics.expect(out.err != nil || out.buf == nil, false) {
		s := w.oom_scratch
		return s, s, s
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
}

@(private = "file")
dsv_sync_cursor :: #force_inline proc "contextless" (w: ^Fast_Dsv, buf, p: [^]u8) {
	if w.out.err == nil {
		w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
}

@(private = "file", cold)
dsv_grow :: #force_no_inline proc(w: ^Fast_Dsv, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if w.out.err == nil {
		w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
	q := write.room(&w.out, need)
	out := &w.out
	if intrinsics.expect(q == nil, false) {
		s := w.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private = "file")
dsv_has_err :: #force_inline proc "contextless" (w: ^Fast_Dsv) -> bool {
	return w.out.err != nil
}

@(private = "file")
dsv_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 {
	return p
}

// Invariant: caller guarantees >= 8 writable bytes at `p`.
@(private = "file")
dsv_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		intrinsics.unaligned_store((^u32le)(p), TRUE_TEXT)
		return p[4:]
	}
	intrinsics.unaligned_store((^u64le)(p), FALSE_TEXT)
	return p[5:]
}

// Invariant: caller guarantees >= 24 writable bytes at `p`.
@(private = "file")
dsv_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

// Invariant: caller guarantees >= 32 writable bytes at `p`.
@(private = "file")
dsv_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

// Invariant: caller guarantees >= DSV_SLOP (64) writable bytes at `p`.
@(private = "file")
dsv_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	#partial switch s.kind {
	case .U64:
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		n, ok := spell.put_f32(p, transmute(f32)u32(s.raw))
		return p[n:], ok
	case .Time:
		intrinsics.mem_copy_non_overlapping(p, raw_data(s.text), len(s.text))
		return p[len(s.text):], true
	}
	return p, false
}

@(private = "file")
dsv_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) {
	_, _, _ = is_obj, count, empty
	return p, 0
}

@(private = "file")
dsv_put_line_end_out :: #force_inline proc(out: ^write.Out, crlf: bool) #no_bounds_check {
	if crlf {
		if p := write.room(out, 2); p != nil {
			p[0], p[1] = '\r', '\n'
			out.cursor += 2
		}
		return
	}
	write.put_byte(out, '\n')
}

// Validates UTF-8 and writes `s` as a delimited cell (header when `keys > 0`, else data cell) into `out`.
@(private = "file")
dsv_put_cell_out :: proc(out: ^write.Out, tables: ^Cell_Tables, cells: Cells, d: tape.Dsv_Options, s: string, col: int, started: bool, keys: int) -> bool #no_bounds_check {
	b := transmute([]u8)s
	if _, valid := kernel.utf8_valid_fast(b); !valid {
		return false
	}
	if len(b) == 0 {
		return write_cell_spelled_out(out, cells, d, b, col, started, keys, false, false)
	}
	if tables.lead[b[0]] {
		return write_cell_spelled_out(out, cells, d, b, col, started, keys, false, has_special_tables(tables, cells, b))
	}
	if has_special_tables(tables, cells, b) {
		return write_cell_spelled_out(out, cells, d, b, col, started, keys, false, true)
	}
	write.put(out, b)
	return true
}

@(private = "file")
dsv_put_string_sync :: #force_no_inline proc(w: ^Fast_Dsv, buf, p, _limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if w.out.err == nil {
		w.out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
	ok := dsv_put_cell_out(&w.out, &w.tables, w.cells, w.d, s, w.col, w.started, 0)
	out := &w.out
	if !ok {
		if intrinsics.expect(out.buf == nil, false) {
			sc := w.oom_scratch
			return sc, sc, sc, false
		}
		return out.buf, out.buf[out.cursor:], out.buf, false
	}
	if out.size - out.cursor < slop {
		if out.err == nil {
			_ = write.room(out, slop)
		}
		if intrinsics.expect(out.err != nil || out.buf == nil, false) {
			sc := w.oom_scratch
			return sc, sc, sc, true
		}
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}
