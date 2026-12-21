package dsv

import "base:runtime"
import "core:io"
import base_sort "stury:lib/base/sort"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: an Odin value written as a delimited text by the plan a typed read of its type is made by, so the names,
// enums and `-` of the tags are the ones a read takes and `unmarshal` returns the value. Flat struct tables stream
// directly into `write.Out` through `Flat_Spec` + `Cell_Tables`; dynamic, nullable, or heterogeneous shapes fall back
// to `Table_Writer`.

// Writes `value`, of a type the plan takes, as a delimited text of `spec` under `opts` in a buffer from `allocator` that the
// caller owns. `plan` is the plan of `T` that `plan_make` made, which a call that writes many values of one type makes
// once, else nil. A nil `value`, mismatched `plan`, or invalid `spec` is `Bad_Option` naming it; a value with no
// delimited spelling (a null, a non-finite float, or invalid UTF-8) is `Refused` (flat-path refusals report `node == 0`).
marshal :: proc(value: ^$T, spec := Spec.Csv, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run(value, T, spec, opts, plan, {}, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the text.
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Csv, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(value, T, spec, opts, plan, sink, allocator)
	return err
}

@(private = "file")
DSV_SLOP :: 64
#assert(DSV_SLOP <= write.ROOM_MAX)

@(private = "file")
FLAT_MAX_COLS :: 64
#assert(FLAT_MAX_COLS * 32 + FLAT_MAX_COLS + 18 <= write.ROOM_MAX)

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
	if oerr := check_stream_write_opts(spec, opts); oerr != nil {
		return nil, oerr
	}
	cells, d, _, rerr := resolve_options(spec, opts, nil)
	if rerr != nil {
		return nil, rerr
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
	return marshal_fallback(value, T, spec, cells, d, &tables, opts, plan, sink, allocator)
}

@(private = "file", cold)
marshal_fallback :: proc(value: rawptr, T: typeid, spec: Spec, cells: Cells, d: tape.Dsv_Options, tables: ^Cell_Tables, opts: Write_Options, plan: ^Plan, sink: io.Writer, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	w: Writer
	writer_start_resolved(&w, spec, cells, d, tables, opts, sink, allocator) or_return
	werr, terr := typed.marshal(value, T, TAG, plan, &w, token, allocator)
	if werr != nil || terr != nil {
		writer_drop(&w)
		return nil, werr if werr != nil else write.typed_error(terr)
	}
	return writer_end(&w)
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
	if plan != nil && (!typed.plan_matches(plan, T, TAG) || plan.root == nil) {
		return false, tape.Bad_Option{"plan"}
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
	Build_Ctx :: struct {
		spec:        ^Flat_Spec,
		plan:        ^Plan,
		width:       int,
		scalar_slop: int,
	}
	bcx := Build_Ctx{spec = spec, plan = plan}
	if typed.struct_each_member(st, TAG, 0, &bcx, proc(ctx: ^Build_Ctx, name: string, type: ^runtime.Type_Info, offset: uintptr, info: typed.Tag_Info, tag_ok: bool) -> bool {
		if !tag_ok {
			return true
		}
		mname := name
		if info.found {
			if ctx.plan == nil {
				if info.escaped || info.omit_empty || info.omit_unset || info.required {
					return true
				}
				if info.head != "" {
					mname = info.head
				}
			} else if info.omit_empty || info.omit_unset {
				return true
			}
		}
		if ctx.width >= FLAT_MAX_COLS {
			return true
		}
		kind, slop, kok := flat_col_kind(type)
		if !kok {
			return true
		}
		ctx.spec.cols[ctx.width] = {name = mname, offset = offset, kind = kind}
		ctx.width += 1
		ctx.scalar_slop += slop
		return false
	}) {
		return false, nil
	}
	width := bcx.width
	scalar_slop := bcx.scalar_slop
	if width == 0 {
		return false, nil
	}
	if plan != nil {
		// Copy the plan's resolved header names so `Plan_Options.rename` and escaped tags match.
		Name_Ctx :: struct {
			cols:  []Col_Desc,
			match: bool,
		}
		ncx := Name_Ctx{cols = spec.cols[:width]}
		_ = typed.plan_for_each_struct(plan, &ncx, proc(ctx: ^Name_Ctx, pl: ^Plan, pst: typed.Plan_Struct, struct_id: u32, count: int, ti: ^runtime.Type_Info) -> bool {
			_, _ = struct_id, ti
			if count != len(ctx.cols) {
				return true
			}
			for i in 0 ..< count {
				mname := typed.struct_member_info(pl, pst, i)
				ctx.cols[i].name = mname
			}
			ctx.match = true
			return true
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
		base_sort.stable_by(spec.cols[:width], proc(a, b: Col_Desc) -> bool { return a.name < b.name })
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
	total := u64(hdr_bytes) + u64(spec.row_count) * u64(est_row) + u64(spec.row_slop)
	return 0 if total > u64(max(int) / 2) else int(total)
}
