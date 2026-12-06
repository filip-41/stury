package dsv

import "base:runtime"
import "core:io"
import "core:slice"
import "core:strings"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: an Odin value written as a delimited text by the plan a typed read of its type is made by, so the names,
// enums and `-` of the tags are the ones a read takes and `unmarshal` returns the value. Flat struct tables stream
// directly into `write.Out` through `Flat_Spec` + `Cell_Tables` (`marshal_flat.odin`); dynamic, nullable, or
// heterogeneous shapes fall back to `Table_Writer`.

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

@(private)
DSV_SLOP :: 64
#assert(DSV_SLOP <= write.ROOM_MAX)

@(private)
DSV_FLAT_STR_MAX :: 256

@(private)
FLAT_MAX_COLS :: 64

@(private)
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

@(private)
Col_Desc :: struct {
	name:   string,
	offset: uintptr,
	kind:   Col_Kind,
}

@(private)
Flat_Spec :: struct {
	cols:      [FLAT_MAX_COLS]Col_Desc,
	width:     int,
	row_count: int,
	elem_size: uintptr,
	base_ptr:  uintptr,
	row_slop:  int,
}

@(private)
Inline_Mode :: enum u8 {
	None,
	Csv,
	Tsv,
	Plain,
}

@(private = "file")
marshal_run :: proc(value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, sink: io.Writer, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if spec > max(Spec) {
		return nil, tape.Bad_Option{"spec"}
	}
	cells, d, _, rerr := resolve_options(spec, opts, nil)
	if rerr != nil {
		return nil, rerr
	}
	if oerr := check_stream_write_opts(opts); oerr != nil {
		return nil, oerr
	}

	tables: Cell_Tables
	init_cell_tables(&tables, cells, d)
	if value != nil && !opts.grow_header && len(opts.header) == 0 && tables.typed_plain {
		flat: Flat_Spec
		if ok, perr := build_flat_spec(T, value, plan, opts, &flat); perr != nil {
			return nil, perr
		} else if ok {
			return marshal_flat_run(&flat, cells, d, &tables, sink, allocator)
		}
	}
	return marshal_fallback(value, T, spec, opts, plan, sink, allocator)
}

@(private = "file", cold)
marshal_fallback :: proc(value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, sink: io.Writer, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	emit :: proc(w: ^Writer, v: rawptr, T: typeid, plan: ^Plan, a: runtime.Allocator) -> (Write_Error, tape.Error) {
		return typed.marshal(v, T, TAG, plan, w, token, a)
	}
	return write.marshal_via_writer(Writer, spec, opts, sink, allocator, writer_start, writer_drop, writer_end, emit, value, T, plan)
}

@(private)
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
		if !typed.is_utf8_string(v) || base.size != size_of(string) {
			return {}, 0, false
		}
		return .String, 0, true
	case ^runtime.Type_Info_Boolean:
		if base.size != 1 {
			return {}, 0, false
		}
		return .Bool, 8, true
	case ^runtime.Type_Info_Integer:
		if !typed.is_platform_int(v) {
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
		if !typed.is_platform_float(v) {
			return {}, 0, false
		}
		switch base.size {
		case 4: return .F32, 32, true
		case 8: return .F64, 32, true
		}
	}
	return {}, 0, false
}

// Compiles a flat struct (or list of flat structs) into `spec` for direct row emission. Returns `(false, nil)` to fall
// back to `Table_Writer` for nullable/enum/time/complex fields, or `(false, Bad_Option{"plan"})` when an explicit
// `plan` does not match `T`.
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
		if typed.struct_field_is_using(st, i) {
			return false, nil
		}
		tag := st.tags[i]
		name := st.names[i]
		if tag != "" {
			if tv, found := typed.tag_value(tag, TAG); found {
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
		_ = typed.plan_for_each_struct(plan, &ncx, proc(ctx: ^Name_Ctx, pl: ^Plan, pst: typed.Plan_Struct, struct_id: u32, count: int, ti: ^runtime.Type_Info) -> runtime.Allocator_Error {
			_, _ = struct_id, ti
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
@(private)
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
