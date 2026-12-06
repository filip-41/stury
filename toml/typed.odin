package toml

import "base:runtime"
import "core:io"
import "core:time"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed reads (`unmarshal`) and typed writes (`marshal`, `marshal_to`) for TOML 1.0 and 1.1.
// A struct's members are named by their tags under `toml`, or else under `stury`.
// The direct TOML marshaler lives in `marshal.odin` and its struct-plan prep in `marshal_prep.odin`.

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
plan_destroy :: typed.plan_destroy

@(private)
TAG :: "toml"

// The plan of `T` for TOML reads and writes, as `typed.plan_make` makes it, which `unmarshal` and `marshal` take.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	o := opts
	if o.keys == nil {
		o.keys = toml_key
	}
	return typed.plan_make(T, TAG, o, allocator)
}

// Reads `src`, a text of `spec`, into `target`, as `typed.read` reads. A key is never repeated, as a repeat is a fault.
@(require_results)
unmarshal :: #force_inline proc(src: []u8, target: ^$T, spec := Spec.Toml_1_1, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_type(src, target, T, spec, read, opts, allocator)
}

@(private = "file")
unmarshal_type :: #force_inline proc(src: []u8, target: rawptr, T: typeid, spec: Spec, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	// A text in pieces is refused by the read, so only a step budget needs the lax walk.
	lax := opts.budget.steps != 0
	switch spec {
	case .Toml_1_0: return unmarshal_as(src, target, T, .Toml_1_0, true, read, opts, allocator) if lax else unmarshal_as(src, target, T, .Toml_1_0, false, read, opts, allocator)
	case .Toml_1_1: return unmarshal_as(src, target, T, .Toml_1_1, true, read, opts, allocator) if lax else unmarshal_as(src, target, T, .Toml_1_1, false, read, opts, allocator)
	}
	return tape.Bad_Option{"spec"}
}

@(private = "file")
unmarshal_as :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $S: Spec, $LAX: bool, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^typed.Text_Reader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		when S == .Toml_1_1 {
			h.optional_seconds = true
		}
		on :: #force_inline proc "contextless" (h: ^typed.Text_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return typed.text_hook(h, s, t, number_value)
		}
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
	}
	return typed.read(src, target, T, &FORMATS[S], TAG, opts, read, allocator, typed.Text_Reader, walk)
}

// Writes `value`, of a type the plan takes, as a TOML text of `spec` under `opts` in a buffer from `allocator` that the
// caller owns. `plan` is the plan of `T` that `plan_make` made, which a call that writes many values of one type makes
// once, else nil. A `Raw` member or a `time.Time` outside years 0 to 9999 is `Bad_Option` naming it, and a value with no
// TOML spelling, such as a null or an unsigned integer past `max(i64)`, is `Refused`.
marshal :: proc(value: ^$T, spec := Spec.Toml_1_1, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the text.
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Toml_1_1, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = write_check(u8(spec), opts); err != nil {
		return nil, err
	}
	if opts.node != tape.ROOT {
		return nil, tape.Bad_Option{"node"}
	}
	needs_reorder := false
	if can_direct_marshal(T, value, opts, plan, &needs_reorder) {
		ft: Fast_Toml
		ft.ascii = opts.ascii
		oom_buf: [TOML_SLOP]u8 = ---
		scratch := write.fast_start(&ft.fast, &oom_buf[0], allocator, sink) or_return
		return write.fast_end(&ft.fast, marshal_out(&ft, value, T, opts, plan, needs_reorder, scratch))
	}
	emit :: proc(w: ^Writer, v: rawptr, T: typeid, plan: ^Plan, a: runtime.Allocator) -> (Write_Error, tape.Error) {
		return typed.marshal(v, T, TAG, plan, w, token, a)
	}
	return write.marshal_via_writer(Writer, spec, opts, sink, allocator, writer_start, writer_drop, writer_end, emit, value, T, plan)
}

// Whether `ti` is a scalar type supported directly by `marshal_direct` in TOML.
@(private = "file")
is_direct_scalar :: proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	if ti.id == time.Time {
		return true
	}
	if ti.id == Raw {
		return false
	}
	base := runtime.type_info_base(ti)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Integer:
		if typed.is_platform_int(v) {
			return base.size == 1 || base.size == 2 || base.size == 4 || base.size == 8
		}
	case ^runtime.Type_Info_Float:
		if typed.is_platform_float(v) {
			return base.size == 4 || base.size == 8
		}
	case ^runtime.Type_Info_Boolean:
		return true
	case ^runtime.Type_Info_String:
		return typed.is_utf8_string(v)
	case ^runtime.Type_Info_Enum:
		eb := runtime.type_info_base(v.base)
		if ei, ok := eb.variant.(^runtime.Type_Info_Integer); ok {
			if typed.is_platform_int(ei) {
				return eb.size == 1 || eb.size == 2 || eb.size == 4 || eb.size == 8
			}
		}
	}
	return false
}

// Whether `ti` is a plain non-SOA, non-raw_union struct (excluding `time.Time` and `Raw`).
@(private)
as_direct_struct :: proc "contextless" (ti: ^runtime.Type_Info) -> (^runtime.Type_Info_Struct, bool) {
	if ti.id == time.Time || ti.id == Raw {
		return nil, false
	}
	base := runtime.type_info_base(ti)
	if v, ok := base.variant.(^runtime.Type_Info_Struct); ok && typed.is_plain_struct(v) {
		return v, true
	}
	return nil, false
}

// Whether `ti` is an inline array/slice/dynamic/bit_set whose elements are scalars or nested inline arrays of scalars.
@(private = "file")
is_direct_inline_array :: proc "contextless" (ti: ^runtime.Type_Info, depth: int) -> bool {
	if depth >= TOML_MAX_DIRECT_DEPTH {
		return false
	}
	base := runtime.type_info_base(ti)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Slice:
		return v.elem.size > 0 && (is_direct_scalar(v.elem) || is_direct_inline_array(v.elem, depth + 1))
	case ^runtime.Type_Info_Dynamic_Array:
		return v.elem.size > 0 && (is_direct_scalar(v.elem) || is_direct_inline_array(v.elem, depth + 1))
	case ^runtime.Type_Info_Array:
		return v.elem.size > 0 && (is_direct_scalar(v.elem) || is_direct_inline_array(v.elem, depth + 1))
	case ^runtime.Type_Info_Enumerated_Array:
		return !v.is_sparse && v.elem.size > 0 && (is_direct_scalar(v.elem) || is_direct_inline_array(v.elem, depth + 1))
	case ^runtime.Type_Info_Bit_Set:
		eb := runtime.type_info_base(v.elem)
		#partial switch _ in eb.variant {
		case ^runtime.Type_Info_Enum, ^runtime.Type_Info_Integer, ^runtime.Type_Info_Rune:
			return true
		}
	}
	return false
}

// Classifies a direct struct field as inline, sub-struct, or array-of-tables.
// Returns `elem_ti` for `.Sub_Struct` or `.Aot`, and `ok = false` for any unsupported field type.
@(private = "file")
classify_field :: proc "contextless" (ti: ^runtime.Type_Info, field_ptr: rawptr, in_aot: bool, depth: int) -> (cls: Field_Class, elem_ti: ^runtime.Type_Info, ok: bool) {
	if is_direct_scalar(ti) || is_direct_inline_array(ti, depth) {
		return .Inline, nil, true
	}
	if _, is_st := as_direct_struct(ti); is_st {
		return .Sub_Struct, ti, true
	}
	base := runtime.type_info_base(ti)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Slice:
		if v.elem.size == 0 {
			return .Inline, nil, false
		}
		if _, is_st := as_direct_struct(v.elem); is_st {
			// Empty slice-of-structs writes inline `key = []` before sections; fall back to `Tape_Writer`.
			// Nested slice-of-structs inside an AoT would need an O(N) scan for emptiness, so fall back there too.
			if in_aot || field_ptr == nil || (^runtime.Raw_Slice)(field_ptr).len == 0 {
				return .Inline, nil, false
			}
			return .Aot, v.elem, true
		}
	case ^runtime.Type_Info_Dynamic_Array:
		if v.elem.size == 0 {
			return .Inline, nil, false
		}
		if _, is_st := as_direct_struct(v.elem); is_st {
			if in_aot || field_ptr == nil || (^runtime.Raw_Dynamic_Array)(field_ptr).len == 0 {
				return .Inline, nil, false
			}
			return .Aot, v.elem, true
		}
	case ^runtime.Type_Info_Array:
		if v.elem.size == 0 || v.count == 0 {
			return .Inline, nil, false
		}
		if _, is_st := as_direct_struct(v.elem); is_st {
			return .Aot, v.elem, true
		}
	case ^runtime.Type_Info_Enumerated_Array:
		if v.is_sparse || v.elem.size == 0 || v.count == 0 {
			return .Inline, nil, false
		}
		if _, is_st := as_direct_struct(v.elem); is_st {
			return .Aot, v.elem, true
		}
	}
	return .Inline, nil, false
}

// Inspects `T` and `value` in O(struct fields) time to decide if direct TOML marshaling applies.
@(private = "file")
can_direct_marshal :: proc(T: typeid, value: rawptr, opts: Write_Options, plan: ^Plan, needs_reorder: ^bool) -> bool {
	if value == nil || opts.indent != 0 || opts.tab {
		return false
	}
	if plan != nil {
		if plan.type != T || plan.tag != TAG {
			return false
		}
		if plan.options.keys != nil && plan.options.keys != toml_key {
			return false
		}
	}
	ti := type_info_of(T)
	if ti == nil {
		return false
	}
	if _, ok := as_direct_struct(ti); !ok {
		return false
	}
	ancestors: [TOML_MAX_DIRECT_DEPTH]typeid = ---
	return check_direct_struct(ti, value, false, 0, ancestors[:], needs_reorder)
}

@(private = "file")
check_direct_struct :: proc(ti: ^runtime.Type_Info, val_ptr: rawptr, in_aot: bool, depth: int, ancestors: []typeid, needs_reorder: ^bool) -> bool #no_bounds_check {
	if depth >= TOML_MAX_DIRECT_DEPTH {
		return false
	}
	for i in 0 ..< depth {
		if ancestors[i] == ti.id {
			return false
		}
	}
	ancestors[depth] = ti.id
	st, ok := as_direct_struct(ti)
	if !ok {
		return false
	}
	has_section := false
	has_omit := false
	for i in 0 ..< int(st.field_count) {
		if typed.struct_field_is_using(st, i) {
			return false
		}
		if st.names[i] == "_" {
			continue
		}
		tag_info, tag_ok := typed.tag_parse(st.tags[i], TAG)
		if !tag_ok {
			return false
		}
		if tag_info.skip {
			continue
		}
		if tag_info.omit_empty || tag_info.omit_unset {
			has_omit = true
		}
		field_ptr := rawptr(uintptr(val_ptr) + st.offsets[i]) if val_ptr != nil else nil
		cls, elem_ti, fok := classify_field(st.types[i], field_ptr, in_aot, depth + 1)
		if !fok {
			return false
		}
		switch cls {
		case .Inline:
			if has_section {
				needs_reorder^ = true
			}
		case .Sub_Struct:
			has_section = true
			if !check_direct_struct(elem_ti, field_ptr, in_aot, depth + 1, ancestors, needs_reorder) {
				return false
			}
		case .Aot:
			has_section = true
			if !check_direct_struct(elem_ti, nil, true, depth + 2, ancestors, needs_reorder) {
				return false
			}
		}
	}
	// Structs with sections track field index via `cur.aux`, so `omitempty`/`omitunset` on section-bearing structs falls back.
	if has_section && has_omit {
		return false
	}
	return true
}
