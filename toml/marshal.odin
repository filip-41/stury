// `simd` is unused when `kernel.NO_SIMD` is true, where inline string writes run 8-byte SWAR loops.
#+vet !unused-imports
package toml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:simd"
import "core:time"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: an Odin value written as a TOML text by the plan a typed read of its type is made by, so the names,
// enums and `-` of the tags are the ones a read takes and `unmarshal` returns the value. The plan of a call is made and
// freed with it when none is given. The value must write as a table, a struct or a map, as TOML's root is.
//
// Structs composed of scalars, inline scalar arrays, sub-structs, and non-empty arrays-of-tables write directly into
// the output buffer via `typed.marshal_direct` with pre-encoded `\nkey = ` prefixes and single-pass SIMD string
// emission. Unsupported dynamic shapes (maps, unions, pointers, empty AoT slices, indented output) fall back to the
// token `Writer`.

// Writes `value`, of a type the plan takes, as a TOML text of `spec` under `opts` in a buffer from `allocator` that the
// caller owns. `plan` is the plan of `T` that `plan_make` made, which a call that writes many values of one type makes
// once, else nil. A `Raw` member or a `time.Time` outside years 0 to 9999 is `Bad_Option` naming it, and a value with no
// TOML spelling, a null or a non-finite float, is `Refused`.
marshal :: proc(value: ^$T, spec := Spec.Toml_1_0, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the text.
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Toml_1_0, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

// Guaranteed free bytes ahead of `p` when `uintptr(p) <= uintptr(limit)`.
// Covers pre-encoded key (`\n` + <= 248 B + ` = ` = 252 B) + inline string value (2 + 192 B = 194 B) + 16 B pad = 462 B <= 512 B.
@(private = "file")
TOML_SLOP :: 512
// Maximum byte length written inline by `toml_put_string_inline`.
@(private = "file")
TOML_INLINE_STR_MAX :: 192
// Maximum bare key length pre-encoded by `toml_key` (`1 + 248 + 3 = 252 <= max(u8)`).
@(private = "file")
TOML_FAST_KEY_MAX :: 248
// Maximum section header length copied inline via `put_fast_bytes`.
@(private = "file")
TOML_FAST_HDR_MAX :: 256
// Maximum container nesting depth accepted by the direct marshaler (fits in `u64` `aot_mask` and `[64]` stacks).
@(private = "file")
TOML_MAX_DIRECT_DEPTH :: 24

#assert(TOML_SLOP <= write.ROOM_MAX)
#assert(1 + TOML_FAST_KEY_MAX + 3 <= int(max(u8)))
#assert((1 + TOML_FAST_KEY_MAX + 3) + (2 + TOML_INLINE_STR_MAX) + 16 <= TOML_SLOP)
#assert(TOML_FAST_HDR_MAX + 16 <= TOML_SLOP)
#assert(TOML_MAX_DIRECT_DEPTH * 2 + 4 < 64)

@(private = "file")
TRUE_TEXT :: u32le('t') | u32le('r') << 8 | u32le('u') << 16 | u32le('e') << 24
@(private = "file")
FALSE_TEXT :: u64le('f') | u64le('a') << 8 | u64le('l') << 16 | u64le('s') << 24 | u64le('e') << 32

// Pre-encodes a bare struct member key (`<= TOML_FAST_KEY_MAX` B) as `\n<name> = ` into `Plan.strings`.
// Non-bare or long keys return 0 and go through `put_member_key`.
@(private)
toml_key :: proc "contextless" (name: string, dst: []u8) -> int #no_bounds_check {
	n := len(name)
	if n == 0 || n > TOML_FAST_KEY_MAX || !is_bare_key(name) {
		return 0
	}
	total := n + 4
	if dst == nil {
		return total
	}
	p := raw_data(dst)
	p[0] = '\n'
	intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), n)
	p[1 + n] = ' '
	p[2 + n] = '='
	p[3 + n] = ' '
	return total
}

@(private = "file")
Field_Class :: enum u8 {
	Inline,
	Sub_Struct,
	Aot,
}

// Per-occurrence struct descriptor in the type tree (path-specific headers for shared struct types).
@(private = "file")
Toml_Node :: struct {
	inline_count: u32,
	sec_lo:       u32,
	sec_count:    u32,
}

// One section (`[path]`) or array-of-tables (`[[path]]`) child of a `Toml_Node`.
@(private = "file")
Toml_Sec :: struct {
	hdr_off:    u32,
	hdr_len:    u32,
	child_node: u32,
	is_aot:     bool,
}

// One distinct struct `typeid` recorded while tracing `T` in `plan.records` order.
@(private = "file")
Trace_Struct :: struct {
	ti:         ^runtime.Type_Info,
	st_info:    ^runtime.Type_Info_Struct,
	plan_st:    typed.Plan_Struct,
	struct_id:  u32,
	sidx_lo:    u32,
	scount:     u32,
	inline_cnt: u32,
}

@(private = "file")
TOML_INLINE_META :: 128
@(private = "file")
TOML_INLINE_NODES :: 32
@(private = "file")
TOML_INLINE_HDR :: 512

@(private = "file")
Toml_Prep :: struct {
	root_ti:      ^runtime.Type_Info,
	sort_keys:    bool,
	ascii:        bool,
	bad_key:      bool,
	inline_base:  []u32,
	inline_sidx:  []u32,
	inline_nodes: []Toml_Node,
	inline_secs:  []Toml_Sec,
	inline_hdr:   []u8,
	order_base:   []u32,
	base_heap:    bool,
	sidx_slice:   []u32,
	sidx_len:     int,
	sidx_dyn:     [dynamic]u32,
	nodes_slice:  []Toml_Node,
	nodes_len:    int,
	nodes_dyn:    [dynamic]Toml_Node,
	secs_slice:   []Toml_Sec,
	secs_len:     int,
	secs_dyn:     [dynamic]Toml_Sec,
	hdr_slice:    []u8,
	hdr_len:      int,
	hdr_dyn:      [dynamic]u8,
	// Scratch used only during `prep_init` to correlate `plan_for_each_struct` with `Type_Info_Struct`.
	trace_list:   [dynamic]u32,          // index into `uniq_structs` for each `.Struct` record in `plan.records` order
	uniq_structs: [dynamic]Trace_Struct, // unique struct types in `T`
	trace_cursor: int,
	allocator:    runtime.Allocator,
}

@(private = "file")
Fast_Toml :: struct {
	out:          write.Out,
	prep:         ^Toml_Prep,
	oom_scratch:  [^]u8,
	nodes:        [^]Toml_Node,
	secs:         [^]Toml_Sec,
	hdr_base:     [^]u8,
	aot_mask:     u64,
	wrote:        bool,
	ascii:        bool,
	node_stack:   [64]u32,
	inline_count: [64]u32,
	aot_hdr_off:  [64]u32,
	aot_hdr_len:  [64]u32,
}

@(private)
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
		ft.oom_scratch = &oom_buf[0]
		defer ft.oom_scratch = nil
		if e := write.out_start(&ft.out, allocator, sink, 0); e != nil {
			return nil, e
		}
		scratch := context.allocator
		if scratch.procedure == nil {
			scratch = allocator
		}
		if err = marshal_out(&ft, value, T, opts, plan, needs_reorder, scratch); err != nil {
			write.out_drop(&ft.out)
			return nil, err
		}
		return write.out_finish(&ft.out)
	}
	return marshal_via_writer(sink, value, T, spec, opts, plan, allocator)
}

@(private = "file")
marshal_via_writer :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	w: Writer
	if err = writer_start(&w, spec, opts, sink, allocator); err != nil {
		return nil, err
	}
	if err = marshal_into(&w, value, T, plan, allocator); err != nil {
		writer_drop(&w)
		return nil, err
	}
	return writer_end(&w)
}

@(private)
marshal_into :: proc(w: ^Writer, value: rawptr, T: typeid, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	werr, err := typed.marshal(value, T, TAG, plan, w, token, allocator)
	if werr != nil {
		return werr
	}
	return write.typed_error(err)
}

// Checks whether a tag string skips the field (`"-"`) or carries `omitempty`/`omitunset` or any invalid flag.
@(private = "file")
inspect_field_tag :: proc "contextless" (tag: string) -> (skip, has_omit, valid: bool) {
	val, found := tag_lookup_value(tag, TAG)
	if !found {
		val, found = tag_lookup_value(tag, "stury")
	}
	if !found {
		return false, false, true
	}
	if val == "-" {
		return true, false, true
	}
	// Walk past name (respecting backslash escapes) to inspect comma-separated flags.
	i := 0
	for i < len(val) {
		if val[i] == '\\' && i + 1 < len(val) {
			i += 2
			continue
		}
		if val[i] == ',' {
			i += 1
			break
		}
		i += 1
	}
	for i < len(val) {
		start := i
		for i < len(val) && val[i] != ',' {
			i += 1
		}
		flag := val[start:i]
		switch flag {
		case "omitempty", "omitunset":
			has_omit = true
		case "required":
		case:
			return false, false, false
		}
		if i < len(val) && val[i] == ',' {
			i += 1
		}
	}
	return false, has_omit, true
}

// Extracts the quoted value for `key` from an Odin struct tag string (matching `reflect.struct_tag_lookup`).
@(private = "file")
tag_lookup_value :: proc "contextless" (tag, key: string) -> (value: string, ok: bool) #no_bounds_check {
	i := 0
	for i < len(tag) {
		for i < len(tag) && tag[i] == ' ' {
			i += 1
		}
		if i >= len(tag) {
			break
		}
		name_lo := i
		for i < len(tag) && tag[i] > ' ' && tag[i] != ':' && tag[i] != '"' && tag[i] != 0x7f {
			i += 1
		}
		if i == name_lo || i + 1 >= len(tag) || tag[i] != ':' || tag[i + 1] != '"' {
			break
		}
		name := tag[name_lo:i]
		i += 2
		val_lo := i
		for i < len(tag) && tag[i] != '"' {
			if tag[i] == '\\' && i + 1 < len(tag) {
				i += 2
				continue
			}
			i += 1
		}
		if i >= len(tag) {
			break
		}
		if name == key {
			return tag[val_lo:i], true
		}
		i += 1
	}
	return "", false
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
		if v.endianness == .Platform || v.endianness == (.Little if ODIN_ENDIAN == .Little else .Big) {
			return base.size == 1 || base.size == 2 || base.size == 4 || base.size == 8
		}
	case ^runtime.Type_Info_Float:
		if v.endianness == .Platform || v.endianness == (.Little if ODIN_ENDIAN == .Little else .Big) {
			return base.size == 4 || base.size == 8
		}
	case ^runtime.Type_Info_Boolean:
		return true
	case ^runtime.Type_Info_String:
		return !v.is_cstring && v.encoding == .UTF_8
	case ^runtime.Type_Info_Enum:
		eb := runtime.type_info_base(v.base)
		if ei, ok := eb.variant.(^runtime.Type_Info_Integer); ok {
			if ei.endianness == .Platform || ei.endianness == (.Little if ODIN_ENDIAN == .Little else .Big) {
				return eb.size == 1 || eb.size == 2 || eb.size == 4 || eb.size == 8
			}
		}
	}
	return false
}

// Whether `ti` is a plain non-SOA, non-raw_union struct (excluding `time.Time` and `Raw`).
@(private = "file")
as_direct_struct :: proc "contextless" (ti: ^runtime.Type_Info) -> (^runtime.Type_Info_Struct, bool) {
	if ti.id == time.Time || ti.id == Raw {
		return nil, false
	}
	base := runtime.type_info_base(ti)
	if v, ok := base.variant.(^runtime.Type_Info_Struct); ok && v.soa_kind == .None && .raw_union not_in v.flags {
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
		if st.usings[i] {
			return false
		}
		if st.names[i] == "_" {
			continue
		}
		skip, omit, tag_ok := inspect_field_tag(st.tags[i])
		if !tag_ok {
			return false
		}
		if skip {
			continue
		}
		if omit {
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

@(private = "file")
marshal_out :: proc(ft: ^Fast_Toml, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, needs_reorder: bool, allocator: runtime.Allocator) -> Write_Error {
	refusal: typed.Marshal_Refusal
	err: tape.Error
	if opts.sort_keys {
		refusal, err = toml_marshal_mode(ft, value, T, plan, true, true, allocator)
	} else if needs_reorder {
		refusal, err = toml_marshal_mode(ft, value, T, plan, false, true, allocator)
	} else {
		refusal, err = toml_marshal_mode(ft, value, T, plan, false, false, allocator)
	}
	if ft.out.err != nil {
		return ft.out.err
	}
	if err != nil {
		return write.typed_error(err)
	}
	if refusal != .None {
		why := write.Refusal.No_Spelling if refusal == .No_Spelling else write.Refusal.Malformed
		return write.Refused{0, why}
	}
	if ft.wrote {
		write.put_byte(&ft.out, '\n')
	}
	return ft.out.err
}

@(private = "file")
toml_marshal_mode :: #force_no_inline proc(
	ft: ^Fast_Toml,
	value: rawptr,
	T: typeid,
	plan: ^Plan,
	$SORT_KEYS, $REORDER: bool,
	allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	ORDER :: typed.Key_Order.Written when REORDER else typed.Key_Order.None

	inline_base: [TOML_INLINE_META]u32 = ---
	inline_sidx: [TOML_INLINE_META]u32 = ---
	inline_nodes: [TOML_INLINE_NODES]Toml_Node = ---
	inline_secs: [TOML_INLINE_NODES]Toml_Sec = ---
	inline_hdr: [TOML_INLINE_HDR]u8 = ---
	prep := Toml_Prep{
		root_ti      = type_info_of(T),
		sort_keys    = SORT_KEYS,
		ascii        = ft.ascii,
		inline_base  = inline_base[:],
		inline_sidx  = inline_sidx[:],
		inline_nodes = inline_nodes[:],
		inline_secs  = inline_secs[:],
		inline_hdr   = inline_hdr[:],
	}
	ft.prep = &prep
	defer ft.prep = nil

	close_container :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = aux
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = toml_grow(ft, buf, p, TOML_SLOP, TOML_SLOP)
		}
		if is_obj {
			return buf, p, limit
		}
		bit := u64(1) << uint(depth + 1)
		if (ft.aot_mask & bit) != 0 {
			ft.aot_mask &~= bit
			return buf, p, limit
		}
		p[0] = ']'
		return buf, p[1:], limit
	}
	put_sep :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		if (ft.aot_mask & (u64(1) << uint(depth))) != 0 {
			return toml_put_aot_sep(ft, buf, p, limit, aux, depth)
		}
		if aux^ != 0 {
			p[0], p[1] = ',', ' '
			return buf, p[2:], limit, false
		}
		aux^ = 1
		return buf, p, limit, false
	}
	put_fast_key :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		idx := aux^
		aux^ = idx + 1
		if intrinsics.expect(idx < ft.inline_count[depth], true) {
			if intrinsics.expect(ft.wrote, true) {
				return buf, p[typed.put_fast_bytes(p, src, size):], limit
			}
			ft.wrote = true
			return buf, p[typed.put_fast_bytes(p, src[1:], size - 1):], limit
		}
		return toml_put_section_key(ft, buf, p, limit, depth, idx)
	}
	put_member_key :: #force_inline proc(ft: ^Fast_Toml, pv: [^]u32, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_, _ = pv, member_id
		idx := aux^
		aux^ = idx + 1
		if idx < ft.inline_count[depth] {
			return toml_put_slow_inline_key(ft, buf, p, limit, name)
		}
		nbuf, np, nlimit := toml_put_section_key(ft, buf, p, limit, depth, idx)
		return nbuf, np, nlimit, true
	}
	prep_plan :: #force_inline proc(ft: ^Fast_Toml, plan: ^Plan, alloc: runtime.Allocator) -> ([^]u32, [^]u32, runtime.Allocator_Error) {
		return toml_prep_init(ft, ft.prep, plan, alloc)
	}
	unprep_plan :: #force_inline proc(ft: ^Fast_Toml) {
		toml_prep_destroy(ft.prep)
	}
	struct_order_base :: #force_inline proc "contextless" (pv: [^]u32, struct_id: u32) -> u32 #no_bounds_check {
		return pv[struct_id]
	}
	noop_lead :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) {
		return buf, p, limit, false
	}
	noop_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 {
		return p
	}
	noop_make_sort :: #force_inline proc "contextless" (dk: typed.Direct_Key) -> (struct{}, bool) {
		_ = dk
		return {}, false
	}
	noop_sort_less :: #force_inline proc "contextless" (a, b: ^struct{}) -> bool {
		return false
	}
	noop_put_sort :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^struct{}) -> ([^]u8, [^]u8, [^]u8, bool) {
		return buf, p, limit, false
	}

	refusal, err := typed.marshal_direct(
		value, T, TAG, plan, ft,
		TOML_SLOP, ORDER, false, true, true,
		toml_buf_state, toml_sync_cursor, toml_grow, toml_has_err,
		toml_put_null, toml_put_bool, toml_put_i64, toml_put_f64, toml_put_rare,
		toml_put_string_inline, toml_put_string_sync,
		toml_open_container, close_container, put_sep, noop_lead, noop_after,
		put_fast_key, put_member_key,
		prep_plan, unprep_plan, struct_order_base,
		noop_make_sort, noop_sort_less, noop_put_sort,
		allocator,
		keys = toml_key,
	)
	if prep.bad_key && err == nil {
		return .No_Spelling, nil
	}
	return refusal, err
}

// Emits an array-of-tables `[[path]]` header for element 0 (rewinding the `[` written by `open_container`)
// and for elements 1..N-1 during list-of-structs frame reuse.
@(private = "file")
toml_put_aot_sep :: #force_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	off := int(ft.aot_hdr_off[depth])
	hlen := int(ft.aot_hdr_len[depth])
	src := ft.hdr_base[off:]
	if intrinsics.expect(aux^ != 0, true) {
		if intrinsics.expect(hlen <= TOML_FAST_HDR_MAX, true) {
			return buf, p[typed.put_fast_bytes(p, src, hlen):], limit, false
		}
		return toml_put_long_hdr(ft, buf, p, src, hlen)
	}
	aux^ = 1
	p := p
	// Rewind the `'['` written by `toml_open_container` before emitting the first `[[section]]` header.
	if !toml_has_err(ft) && uintptr(p) > uintptr(buf) {
		p = p[-1:]
	}
	skip := 0
	if !ft.wrote {
		ft.wrote = true
		skip = 2
	}
	wlen := hlen - skip
	if intrinsics.expect(wlen <= TOML_FAST_HDR_MAX, true) {
		return buf, p[typed.put_fast_bytes(p, src[skip:], wlen):], limit, false
	}
	return toml_put_long_hdr(ft, buf, p, src[skip:], wlen)
}

@(private = "file", cold)
toml_put_section_key :: #force_no_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, depth: int, idx: u32) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	buf, p, limit := buf, p, limit
	node := &ft.nodes[ft.node_stack[depth]]
	sec := &ft.secs[node.sec_lo + (idx - node.inline_count)]
	if sec.is_aot {
		// Ensure `open_container`'s 1-byte `'['` cannot trigger `grow` (or flush to a sink) before `put_sep` rewinds it.
		if uintptr(p) >= uintptr(limit) {
			buf, p, limit = toml_grow(ft, buf, p, TOML_SLOP + 16, TOML_SLOP)
		}
		ft.aot_mask |= u64(1) << uint(depth + 1)
		ft.aot_hdr_off[depth + 1] = sec.hdr_off
		ft.aot_hdr_len[depth + 1] = sec.hdr_len
		ft.node_stack[depth + 2] = sec.child_node
		ft.inline_count[depth + 2] = ft.nodes[sec.child_node].inline_count
		return buf, p, limit
	}
	ft.node_stack[depth + 1] = sec.child_node
	ft.inline_count[depth + 1] = ft.nodes[sec.child_node].inline_count
	src := ft.hdr_base[int(sec.hdr_off):]
	hlen := int(sec.hdr_len)
	skip := 0
	if !ft.wrote {
		ft.wrote = true
		skip = 2
	}
	wlen := hlen - skip
	if intrinsics.expect(wlen <= TOML_FAST_HDR_MAX, true) {
		return buf, p[typed.put_fast_bytes(p, src[skip:], wlen):], limit
	}
	nbuf, np, nlimit, _ := toml_put_long_hdr(ft, buf, p, src[skip:], wlen)
	return nbuf, np, nlimit
}

@(private = "file", cold)
toml_put_long_hdr :: #force_no_inline proc(ft: ^Fast_Toml, buf, p: [^]u8, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(ft.out.err != nil, false) {
		sc := ft.oom_scratch
		return sc, sc, sc, true
	}
	ft.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.put(&ft.out, src[:size])
	nbuf, np, nlimit, _ := toml_resync_room(ft, TOML_SLOP)
	return nbuf, np, nlimit, true
}

@(private = "file", cold)
toml_put_slow_inline_key :: #force_no_inline proc(ft: ^Fast_Toml, buf, p, limit: [^]u8, name: string) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	if ft.wrote {
		p[0] = '\n'
		p = p[1:]
	} else {
		ft.wrote = true
	}
	if is_bare_key(name) && len(name) <= TOML_FAST_KEY_MAX {
		intrinsics.mem_copy_non_overlapping(p, raw_data(name), len(name))
		p = p[len(name):]
		p[0], p[1], p[2] = ' ', '=', ' '
		return buf, p[3:], limit, true
	}
	if is_bare_key(name) {
		ft.out.cursor = int(intrinsics.ptr_sub(p, buf))
		write.put(&ft.out, transmute([]u8)name)
		write.put(&ft.out, transmute([]u8)string(" = "))
		return toml_resync_room(ft, TOML_SLOP)
	}
	if wrote := toml_put_string_inline(p, name); wrote > 0 {
		p = p[wrote:]
		p[0], p[1], p[2] = ' ', '=', ' '
		return buf, p[3:], limit, true
	}
	ok: bool
	buf, p, limit, ok = toml_put_string_sync(ft, buf, p, limit, name, TOML_SLOP)
	if !ok {
		return buf, p, limit, false
	}
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = toml_grow(ft, buf, p, TOML_SLOP, TOML_SLOP)
	}
	p[0], p[1], p[2] = ' ', '=', ' '
	return buf, p[3:], limit, true
}

// Invariant: caller guarantees >= 2 writable bytes at `p`.
@(private = "file")
toml_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	_ = count
	if is_obj {
		return p, 0
	}
	if empty {
		p[0], p[1] = '[', ']'
		return p[2:], 0
	}
	p[0] = '['
	return p[1:], 0
}

@(private = "file")
toml_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 {
	return p
}

// Invariant: caller guarantees >= 8 writable bytes at `p`.
@(private = "file")
toml_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		intrinsics.unaligned_store((^u32le)(p), TRUE_TEXT)
		return p[4:]
	}
	intrinsics.unaligned_store((^u64le)(p), FALSE_TEXT)
	return p[5:]
}

// Invariant: caller guarantees >= 24 writable bytes at `p`.
@(private = "file")
toml_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

// Invariant: caller guarantees >= 32 writable bytes at `p`.
@(private = "file")
toml_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

// Invariant: caller guarantees >= 64 writable bytes at `p`.
@(private = "file")
toml_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	#partial switch s.kind {
	case .U64:
		if s.raw > u64(max(i64)) {
			return p, false
		}
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		n, ok := spell.put_f32(p, transmute(f32)u32(s.raw))
		return p[n:], ok
	case .Time:
		p[0] = '"'
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(s.text), len(s.text))
		p[1 + len(s.text)] = '"'
		return p[len(s.text) + 2:], true
	}
	return p, false
}

when !kernel.NO_SIMD {
	@(private = "file")
	TOML_V :: #simd[16]u8
	@(private = "file")
	TOML_PAD :: TOML_V(' ')

	@(private = "file")
	toml_dirty16 :: #force_inline proc "contextless" (v: TOML_V) -> TOML_V {
		return kernel.control_or_high16(v, true) | simd.lanes_eq(v, TOML_V('"')) | simd.lanes_eq(v, TOML_V('\\'))
	}
}

@(private = "file")
toml_swar_dirty :: #force_inline proc "contextless" (x: u64) -> bool {
	ONES :: u64(0x0101_0101_0101_0101)
	HIGH :: u64(0x8080_8080_8080_8080)
	has_zero :: #force_inline proc "contextless" (x: u64) -> u64 {
		return (x - ONES) & ~x & HIGH
	}
	small := (x - 0x20 * ONES) & ~x & HIGH
	return small | has_zero(x ~ '"' * ONES) | has_zero(x ~ '\\' * ONES) | has_zero(x ~ 0x7F * ONES) | (x & HIGH) != 0
}

// Writes a clean printable-ASCII TOML basic string (`<= TOML_INLINE_STR_MAX` B) directly into `p` in one pass
// (caller guarantees `>= 2 + TOML_INLINE_STR_MAX + 16` writable bytes). Returns bytes written (`n + 2`) or `0` to delegate.
@(private = "file", require_results)
toml_put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	n := len(s)
	if n == 0 {
		p[0], p[1] = '"', '"'
		return 2
	}
	if n > TOML_INLINE_STR_MAX {
		return 0
	}
	src := raw_data(s)
	dst := p[1:]
	when !kernel.NO_SIMD && ODIN_ENDIAN == .Little {
		if n < 16 {
			v, live, ok := kernel.head16(src, n)
			if ok {
				v = simd.select(simd.lanes_ne(live, TOML_V(0)), v, TOML_PAD)
				if !kernel.any_lane16(toml_dirty16(v)) {
					p[0] = '"'
					kernel.store16(dst, v)
					p[1 + n] = '"'
					return n + 2
				}
				return 0
			}
			// Fallback when `src` sits within 16 B of a page boundary.
			if n >= 8 {
				a := intrinsics.unaligned_load((^u64)(src))
				b := intrinsics.unaligned_load((^u64)(src[n - 8:]))
				if !toml_swar_dirty(a) && !toml_swar_dirty(b) {
					p[0] = '"'
					intrinsics.unaligned_store((^u64)(dst), a)
					intrinsics.unaligned_store((^u64)(dst[n - 8:]), b)
					p[1 + n] = '"'
					return n + 2
				}
				return 0
			}
			for i in 0 ..< n {
				c := src[i]
				if c < 0x20 || c >= 0x7F || c == '"' || c == '\\' {
					return 0
				}
				dst[i] = c
			}
			p[0] = '"'
			p[1 + n] = '"'
			return n + 2
		}
		if n <= 32 {
			v0 := kernel.load16(src)
			v1 := kernel.load16(src[n - 16:])
			if !kernel.any_lane16(toml_dirty16(v0) | toml_dirty16(v1)) {
				p[0] = '"'
				kernel.store16(dst, v0)
				kernel.store16(dst[n - 16:], v1)
				p[1 + n] = '"'
				return n + 2
			}
			return 0
		}
		dirty := TOML_V(0)
		i := 0
		for ; i + 16 < n; i += 16 {
			v := kernel.load16(src[i:])
			kernel.store16(dst[i:], v)
			dirty |= toml_dirty16(v)
		}
		tail := kernel.load16(src[n - 16:])
		kernel.store16(dst[n - 16:], tail)
		dirty |= toml_dirty16(tail)
		if !kernel.any_lane16(dirty) {
			p[0] = '"'
			p[1 + n] = '"'
			return n + 2
		}
		return 0
	} else {
		if n >= 8 {
			i := 0
			for ; i + 8 < n; i += 8 {
				w := intrinsics.unaligned_load((^u64)(src[i:]))
				if toml_swar_dirty(w) {
					return 0
				}
				intrinsics.unaligned_store((^u64)(dst[i:]), w)
			}
			tail := intrinsics.unaligned_load((^u64)(src[n - 8:]))
			if toml_swar_dirty(tail) {
				return 0
			}
			intrinsics.unaligned_store((^u64)(dst[n - 8:]), tail)
			p[0] = '"'
			p[1 + n] = '"'
			return n + 2
		}
		for i in 0 ..< n {
			c := src[i]
			if c < 0x20 || c >= 0x7F || c == '"' || c == '\\' {
				return 0
			}
			dst[i] = c
		}
		p[0] = '"'
		p[1 + n] = '"'
		return n + 2
	}
}

@(private = "file", cold)
toml_put_string_sync :: #force_no_inline proc(ft: ^Fast_Toml, buf, p, _limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if intrinsics.expect(ft.out.err != nil, false) {
		sc := ft.oom_scratch
		return sc, sc, sc, true
	}
	ft.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
		return toml_resync_fail(ft)
	}
	_ = spell_basic_out(&ft.out, nil, s, false, ft.ascii, true)
	return toml_resync_room(ft, slop)
}

@(private = "file")
toml_buf_state :: #force_inline proc "contextless" (ft: ^Fast_Toml, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	out := &ft.out
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
}

@(private = "file")
toml_sync_cursor :: #force_inline proc "contextless" (ft: ^Fast_Toml, buf, p: [^]u8) {
	if ft.out.err == nil {
		ft.out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
}

@(private = "file", cold)
toml_grow :: #force_no_inline proc(ft: ^Fast_Toml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if intrinsics.expect(ft.out.err != nil, false) {
		s := ft.oom_scratch
		return s, s, s
	}
	ft.out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(&ft.out, need)
	out := &ft.out
	if intrinsics.expect(q == nil, false) {
		s := ft.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private = "file")
toml_has_err :: #force_inline proc "contextless" (ft: ^Fast_Toml) -> bool {
	return ft.out.err != nil
}

@(private = "file", require_results)
toml_resync_fail :: #force_inline proc "contextless" (ft: ^Fast_Toml) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &ft.out
	if intrinsics.expect(out.buf == nil, false) {
		sc := ft.oom_scratch
		return sc, sc, sc, false
	}
	return out.buf, out.buf[out.cursor:], out.buf, false
}

@(private = "file", require_results)
toml_resync_room :: #force_inline proc(ft: ^Fast_Toml, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &ft.out
	if out.size - out.cursor < slop {
		if out.err == nil {
			_ = write.room(out, slop)
		}
		if intrinsics.expect(out.buf == nil || out.err != nil, false) {
			sc := ft.oom_scratch
			return sc, sc, sc, true
		}
	}
	if intrinsics.expect(out.buf == nil, false) {
		sc := ft.oom_scratch
		return sc, sc, sc, true
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}

// ---------------------------------------------------------------------------
// Struct Prep: inline-before-section ordering + path-specific header table
// ---------------------------------------------------------------------------

@(private = "file", require_results)
toml_inline_grow :: proc(inline_buf: []$T, dyn: ^[dynamic]T, cur_len, need: int) -> ([]T, runtime.Allocator_Error) #no_bounds_check {
	using_dyn := cap(dyn^) > 0
	if !using_dyn && need <= len(inline_buf) {
		return inline_buf, nil
	}
	if dyn.allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	if !using_dyn {
		target := max(need * 2, len(inline_buf) * 2)
		if err := non_zero_resize(dyn, target); err != nil || len(dyn^) < target || raw_data(dyn^) == nil {
			return nil, err if err != nil else .Out_Of_Memory
		}
		if cur_len > 0 {
			intrinsics.mem_copy_non_overlapping(raw_data(dyn^), raw_data(inline_buf), cur_len * size_of(T))
		}
	} else if len(dyn^) < need {
		target := max(need * 2, len(dyn^) * 2)
		if err := non_zero_resize(dyn, target); err != nil || len(dyn^) < target || raw_data(dyn^) == nil {
			return nil, err if err != nil else .Out_Of_Memory
		}
	}
	return dyn[:], nil
}

// Replays `typed.plan_make`'s exact block allocation order on `ti` so `prep.trace_list` aligns 1:1 with
// `typed.plan_for_each_struct`.
@(private = "file", require_results)
trace_plan_structs :: proc(prep: ^Toml_Prep, root_ti: ^runtime.Type_Info, alloc: runtime.Allocator) -> runtime.Allocator_Error {
	Block_Recs :: [dynamic]u32
	blocks: [dynamic]Block_Recs
	blocks.allocator = alloc
	defer {
		for b in blocks {
			delete(b)
		}
		delete(blocks)
	}
	seen_lists: [dynamic]typeid
	seen_lists.allocator = alloc
	defer delete(seen_lists)

	find_or_add_struct :: proc(prep: ^Toml_Prep, ti: ^runtime.Type_Info) -> (idx: u32, is_new: bool, err: runtime.Allocator_Error) {
		for &u, i in prep.uniq_structs {
			if u.ti.id == ti.id {
				return u32(i), false, nil
			}
		}
		st, _ := as_direct_struct(ti)
		idx = u32(len(prep.uniq_structs))
		append(&prep.uniq_structs, Trace_Struct{ti = ti, st_info = st, struct_id = max(u32)}) or_return
		return idx, true, nil
	}

	trace_struct :: proc(
		prep: ^Toml_Prep,
		ti: ^runtime.Type_Info,
		blocks: ^[dynamic][dynamic]u32,
		seen_lists: ^[dynamic]typeid,
		alloc: runtime.Allocator,
	) -> runtime.Allocator_Error {
		st, _ := as_direct_struct(ti)
		my_block := len(blocks^)
		blk: [dynamic]u32
		blk.allocator = alloc
		append(blocks, blk) or_return

		// Pass 1: record direct sub-struct fields in this block (matches `fill_struct` setting `records[r].kind = .Struct` in parent block).
		for i in 0 ..< int(st.field_count) {
			if st.names[i] == "_" {
				continue
			}
			skip, _, _ := inspect_field_tag(st.tags[i])
			if skip {
				continue
			}
			if _, is_sub := as_direct_struct(st.types[i]); is_sub {
				u_idx, _, err := find_or_add_struct(prep, st.types[i])
				if err != nil {
					return err
				}
				append(&blocks[my_block], u_idx) or_return
			}
		}
		// Pass 2: recurse in field order to allocate child blocks in the exact order `plan.odin` allocates them.
		for i in 0 ..< int(st.field_count) {
			if st.names[i] == "_" {
				continue
			}
			skip, _, _ := inspect_field_tag(st.tags[i])
			if skip {
				continue
			}
			fti := st.types[i]
			if _, is_sub := as_direct_struct(fti); is_sub {
				// Only allocate a block the first time this struct `typeid` is expanded.
				already := false
				for &u in prep.uniq_structs {
					if u.ti.id == fti.id {
						already = u.scount != 0 || u.sidx_lo != 0
						if !already {
							u.sidx_lo = 1 // mark expanded
						}
						break
					}
				}
				if !already {
					trace_struct(prep, fti, blocks, seen_lists, alloc) or_return
				}
				continue
			}
			// Check for list-of-struct (AoT): `fill_list` allocates a 1-record list block if `fti.id` is unseen.
			elem_ti: ^runtime.Type_Info
			base := runtime.type_info_base(fti)
			#partial switch v in base.variant {
			case ^runtime.Type_Info_Slice:            elem_ti = v.elem
			case ^runtime.Type_Info_Dynamic_Array:    elem_ti = v.elem
			case ^runtime.Type_Info_Array:            elem_ti = v.elem
			case ^runtime.Type_Info_Enumerated_Array: elem_ti = v.elem
			}
			if elem_ti != nil {
				if _, is_sub := as_direct_struct(elem_ti); is_sub {
					list_seen := false
					for lid in seen_lists^ {
						if lid == fti.id {
							list_seen = true
							break
						}
					}
					if !list_seen {
						append(seen_lists, fti.id) or_return
						u_idx, _, err := find_or_add_struct(prep, elem_ti)
						if err != nil {
							return err
						}
						lblk: [dynamic]u32
						lblk.allocator = alloc
						append(blocks, lblk) or_return
						append(&blocks[len(blocks^) - 1], u_idx) or_return
						already := prep.uniq_structs[u_idx].sidx_lo != 0
						if !already {
							prep.uniq_structs[u_idx].sidx_lo = 1
							trace_struct(prep, elem_ti, blocks, seen_lists, alloc) or_return
						}
					}
				}
			}
		}
		return nil
	}

	root_idx, _, err := find_or_add_struct(prep, root_ti)
	if err != nil {
		return err
	}
	root_blk: [dynamic]u32
	root_blk.allocator = alloc
	append(&blocks, root_blk) or_return
	append(&blocks[0], root_idx) or_return
	prep.uniq_structs[root_idx].sidx_lo = 1
	trace_struct(prep, root_ti, &blocks, &seen_lists, alloc) or_return

	// Reset temporary `sidx_lo` expansion markers before `on_struct` fills real offsets.
	for &u in prep.uniq_structs {
		u.sidx_lo = 0
	}
	for b in blocks {
		for u_idx in b {
			append(&prep.trace_list, u_idx) or_return
		}
	}
	return nil
}

// Returns the `Field_Class` of the `fi`-th non-skipped field in `st`.
@(private = "file")
struct_field_class :: proc "contextless" (st: ^runtime.Type_Info_Struct, target_fi: int) -> (cls: Field_Class, elem_ti: ^runtime.Type_Info) {
	fi := 0
	for i in 0 ..< int(st.field_count) {
		if st.names[i] == "_" {
			continue
		}
		skip, _, _ := inspect_field_tag(st.tags[i])
		if skip {
			continue
		}
		if fi == target_fi {
			fti := st.types[i]
			if _, is_sub := as_direct_struct(fti); is_sub {
				return .Sub_Struct, fti
			}
			base := runtime.type_info_base(fti)
			et: ^runtime.Type_Info
			#partial switch v in base.variant {
			case ^runtime.Type_Info_Slice:            et = v.elem
			case ^runtime.Type_Info_Dynamic_Array:    et = v.elem
			case ^runtime.Type_Info_Array:            et = v.elem
			case ^runtime.Type_Info_Enumerated_Array: et = v.elem
			}
			if et != nil {
				if _, is_sub := as_direct_struct(et); is_sub {
					return .Aot, et
				}
			}
			return .Inline, nil
		}
		fi += 1
	}
	return .Inline, nil
}

@(private = "file", require_results)
toml_prep_init :: proc(ft: ^Fast_Toml, prep: ^Toml_Prep, plan: ^Plan, allocator: runtime.Allocator) -> ([^]u32, [^]u32, runtime.Allocator_Error) #no_bounds_check {
	prep.allocator = allocator
	prep.sidx_dyn.allocator = allocator
	prep.nodes_dyn.allocator = allocator
	prep.secs_dyn.allocator = allocator
	prep.hdr_dyn.allocator = allocator
	prep.trace_list.allocator = allocator
	prep.uniq_structs.allocator = allocator

	n_meta := typed.plan_meta_count(plan)
	if n_meta > len(prep.inline_base) {
		if allocator.procedure == nil {
			return nil, nil, .Out_Of_Memory
		}
		mem, err := make([]u32, n_meta, allocator)
		if err != nil || len(mem) < n_meta || raw_data(mem) == nil {
			return nil, nil, err if err != nil else .Out_Of_Memory
		}
		prep.order_base, prep.base_heap = mem, true
	} else {
		prep.order_base = prep.inline_base[:n_meta]
	}
	for i in 0 ..< n_meta {
		prep.order_base[i] = max(u32)
	}
	prep.sidx_slice = prep.inline_sidx
	prep.nodes_slice = prep.inline_nodes
	prep.secs_slice = prep.inline_secs
	prep.hdr_slice = prep.inline_hdr

	if err := trace_plan_structs(prep, prep.root_ti, allocator); err != nil {
		return nil, nil, err
	}
	if err := typed.plan_for_each_struct(plan, prep, toml_prep_struct); err != nil {
		return nil, nil, err
	}

	// Build path-specific `Toml_Node`s, `Toml_Sec`s, and pre-built `\n\n[path]` / `\n\n[[path]]` headers.
	path_tmp: [dynamic]u8
	path_tmp.allocator = allocator
	defer delete(path_tmp)
	if _, err := toml_build_node(prep, plan, 0, &path_tmp); err != nil {
		return nil, nil, err
	}
	// Append 16-byte pad to `hdr_slice` so `typed.put_fast_bytes` can safely load 16 bytes from any header.
	pad_end := prep.hdr_len + 16
	perr: runtime.Allocator_Error
	if prep.hdr_slice, perr = toml_inline_grow(prep.inline_hdr, &prep.hdr_dyn, prep.hdr_len, pad_end); perr != nil {
		return nil, nil, perr
	}
	for i in prep.hdr_len ..< pad_end {
		prep.hdr_slice[i] = 0
	}

	ft.nodes = raw_data(prep.nodes_slice)
	ft.secs = raw_data(prep.secs_slice)
	ft.hdr_base = raw_data(prep.hdr_slice)
	ft.node_stack[1] = 0
	ft.inline_count[1] = prep.nodes_slice[0].inline_count
	return raw_data(prep.order_base), raw_data(prep.sidx_slice), nil
}

@(private = "file", require_results)
toml_prep_struct :: proc(prep: ^Toml_Prep, plan: ^Plan, st: typed.Plan_Struct, struct_id: u32, scount: int) -> runtime.Allocator_Error #no_bounds_check {
	u_idx := prep.trace_list[prep.trace_cursor]
	prep.trace_cursor += 1
	if prep.order_base[struct_id] != max(u32) {
		return nil
	}
	u := &prep.uniq_structs[u_idx]
	u.plan_st = st
	u.struct_id = struct_id
	u.scount = u32(scount)

	lo := prep.sidx_len
	err: runtime.Allocator_Error
	if prep.sidx_slice, err = toml_inline_grow(prep.inline_sidx, &prep.sidx_dyn, lo, lo + scount); err != nil {
		return err
	}
	sub := prep.sidx_slice[lo:lo + scount]
	prep.sidx_len += scount

	// Stable partition: inline fields first, section/AoT fields second.
	inline_n := 0
	for fi in 0 ..< scount {
		cls, _ := struct_field_class(u.st_info, fi)
		if cls == .Inline {
			sub[inline_n] = u32(fi)
			inline_n += 1
		}
	}
	sec_pos := inline_n
	for fi in 0 ..< scount {
		cls, _ := struct_field_class(u.st_info, fi)
		if cls != .Inline {
			sub[sec_pos] = u32(fi)
			sec_pos += 1
		}
	}
	if prep.sort_keys {
		// Insertion-sort inline group and section group independently by serialized key name.
		sort_group :: proc(plan: ^Plan, st: typed.Plan_Struct, g: []u32) #no_bounds_check {
			for a in 1 ..< len(g) {
				cur_idx := g[a]
				_, na := typed.struct_member_info(plan, st, int(cur_idx))
				j := a - 1
				for j >= 0 {
					_, nb := typed.struct_member_info(plan, st, int(g[j]))
					if !(na < nb) {
						break
					}
					g[j + 1] = g[j]
					j -= 1
				}
				g[j + 1] = cur_idx
			}
		}
		sort_group(plan, st, sub[:inline_n])
		sort_group(plan, st, sub[inline_n:])
	}
	u.sidx_lo = u32(lo)
	u.inline_cnt = u32(inline_n)
	prep.order_base[struct_id] = u32(lo)
	return nil
}

// Appends a TOML-spelled header key segment (bare or basic-quoted) to `dst`.
@(private = "file", require_results)
append_header_segment :: proc(dst: ^[dynamic]u8, name: string, ascii: bool, bad_key: ^bool) -> runtime.Allocator_Error {
	if is_bare_key(name) {
		append(dst, name) or_return
		return nil
	}
	if !utf8.valid_string(name) {
		bad_key^ = true
		return nil
	}
	return spell_basic_out(nil, dst, name, false, ascii, false)
}

@(private = "file", require_results)
toml_build_node :: proc(prep: ^Toml_Prep, plan: ^Plan, u_idx: u32, path_tmp: ^[dynamic]u8) -> (node_id: u32, err: runtime.Allocator_Error) #no_bounds_check {
	u := prep.uniq_structs[u_idx]
	node_id = u32(prep.nodes_len)
	prep.nodes_slice = toml_inline_grow(prep.inline_nodes, &prep.nodes_dyn, prep.nodes_len, prep.nodes_len + 1) or_return
	prep.nodes_len += 1

	sec_count := int(u.scount - u.inline_cnt)
	sec_lo := u32(prep.secs_len)
	if sec_count > 0 {
		prep.secs_slice = toml_inline_grow(prep.inline_secs, &prep.secs_dyn, prep.secs_len, prep.secs_len + sec_count) or_return
		prep.secs_len += sec_count
	}
	prep.nodes_slice[node_id] = Toml_Node{
		inline_count = u.inline_cnt,
		sec_lo       = sec_lo,
		sec_count    = u32(sec_count),
	}

	base_path_len := len(path_tmp^)
	for k in 0 ..< sec_count {
		fi := int(prep.sidx_slice[int(u.sidx_lo) + int(u.inline_cnt) + k])
		_, name := typed.struct_member_info(plan, u.plan_st, fi)
		cls, elem_ti := struct_field_class(u.st_info, fi)
		is_aot := cls == .Aot

		resize(path_tmp, base_path_len)
		if base_path_len > 0 {
			append(path_tmp, '.') or_return
		}
		append_header_segment(path_tmp, name, prep.ascii, &prep.bad_key) or_return

		// Emit `\n\n[path]` or `\n\n[[path]]` into `prep.hdr_slice`.
		brackets := 2 if is_aot else 1
		hlen := 2 + brackets + len(path_tmp^) + brackets
		hoff := prep.hdr_len
		prep.hdr_slice = toml_inline_grow(prep.inline_hdr, &prep.hdr_dyn, hoff, hoff + hlen) or_return
		prep.hdr_len += hlen
		hp := prep.hdr_slice[hoff:]
		hp[0], hp[1] = '\n', '\n'
		pos := 2
		hp[pos] = '['
		pos += 1
		if is_aot {
			hp[pos] = '['
			pos += 1
		}
		copy(hp[pos:], path_tmp[:])
		pos += len(path_tmp^)
		hp[pos] = ']'
		pos += 1
		if is_aot {
			hp[pos] = ']'
		}

		// Locate child `Trace_Struct` by `elem_ti.id` and recurse.
		child_u := u32(0)
		for &cand, ci in prep.uniq_structs {
			if cand.ti.id == elem_ti.id {
				child_u = u32(ci)
				break
			}
		}
		child_node := toml_build_node(prep, plan, child_u, path_tmp) or_return
		prep.secs_slice[int(sec_lo) + k] = Toml_Sec{
			hdr_off    = u32(hoff),
			hdr_len    = u32(hlen),
			child_node = child_node,
			is_aot     = is_aot,
		}
	}
	resize(path_tmp, base_path_len)
	return node_id, nil
}

@(private = "file")
toml_prep_destroy :: proc(prep: ^Toml_Prep) {
	if prep.base_heap {
		delete(prep.order_base, prep.allocator)
	}
	delete(prep.sidx_dyn)
	delete(prep.nodes_dyn)
	delete(prep.secs_dyn)
	delete(prep.hdr_dyn)
	delete(prep.trace_list)
	delete(prep.uniq_structs)
}
