package typed

import "base:runtime"
import "core:time"
import "stury:lib/core/tape"

// RTTI type compilation for `plan_make`: walks an Odin `Type_Info` graph into flat `Record` blocks,
// builds per-struct lookup hash tables, pre-encodes format keys, and resolves record indices into pointers.

// The plan of `T` for the formats whose struct tags are read under `tag`, allocated with `allocator`. A type the read
// cannot take is `Bad_Option` naming the member, or the type, that it cannot take, with nothing allocated.
@(require_results)
plan_make :: proc(T: typeid, tag: string, opts := Plan_Options{}, allocator := context.allocator) -> (p: Plan, err: tape.Error) {
	ti := type_info_of(T)
	if ti == nil {
		return {}, tape.Bad_Option{"type"}
	}
	b := Builder{tag = tag, options = opts, allocator = allocator}
	b.records.allocator, b.meta.allocator, b.slots.allocator = allocator, allocator, allocator
	b.arms.allocator, b.strings.allocator, b.blocks.allocator = allocator, allocator, allocator
	b.ends.allocator, b.unions.allocator, b.spelled.allocator, b.visiting.allocator = allocator, allocator, allocator, allocator
	defer {
		delete(b.blocks)
		delete(b.ends)
		delete(b.unions)
		delete(b.spelled)
		delete(b.visiting)
	}
	root := plan_block(&b, 1, nil)
	fill(&b, root, ti, "")
	if b.err == nil {
		b.err = plan_finish(&b, &p)
	}
	if b.err != nil {
		delete(b.records)
		delete(b.meta)
		delete(b.slots)
		delete(b.arms)
		delete(b.strings)
		return {}, b.err
	}
	p.type, p.size, p.tag, p.options, p.allocator = T, ti.size, tag, opts, allocator
	p.root = &p.records[root + 1]
	return p, nil
}

// The state of a plan build. Records refer to each other by index until `plan_finish` makes the indexes addresses.
// Uses dynamic arrays (not `map`) for temporary lookup tables so `plan_make` works on LIFO allocators like `mem.Stack`
// (where `runtime.map_reserve_dynamic` fails with `.Invalid_Pointer` on growth) and reports duplicate keys deterministically.
@(private)
Builder :: struct {
	tag:       string,
	options:   Plan_Options,
	allocator: runtime.Allocator,
	records:   [dynamic]Record,
	meta:      [dynamic]Meta,
	slots:     [dynamic]u32,
	arms:      [dynamic]Arm,
	strings:   [dynamic]u8,
	blocks:    [dynamic]Type_Block, // compiled block per typeid for recursive reuse
	ends:      [dynamic]Struct_End, // `(block, end)` pair per compiled struct block
	unions:    [dynamic]Union_Arms, // starting arm index per compiled union typeid
	err:       tape.Error,
	// The names of `strings`, as spans until `plan_finish` gives them their place.
	spelled:   [dynamic]Spelled,
	// Active wrapper/union `typeid`s during `classes_of` to break recursive pointer-union cycles.
	visiting:  [dynamic]typeid,
}

@(private = "file")
Type_Block :: struct { type: typeid, at: int }
@(private)
Struct_End :: struct { block, end: int }
@(private = "file")
Union_Arms :: struct { type: typeid, arms: u32 }
@(private)
Spelled :: struct { at, lo, n: int }

@(private)
b_push :: #force_inline proc(b: ^Builder, list: ^[dynamic]$T, x: T) -> bool {
	if added, err := append(list, x); err != nil || added == 0 {
		b.err = err if err != nil else .Out_Of_Memory
		return false
	}
	return true
}

@(private)
find_block :: proc(b: ^Builder, type: typeid) -> (int, bool) {
	for e in b.blocks { if e.type == type { return e.at, true } }
	return 0, false
}

@(private = "file")
find_union :: proc(b: ^Builder, type: typeid) -> (u32, bool) {
	for e in b.unions { if e.type == type { return e.arms, true } }
	return 0, false
}

@(private)
find_end :: proc(b: ^Builder, block: int) -> int {
	lo, hi := 0, len(b.ends)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if b.ends[mid].block < block { lo = mid + 1 } else { hi = mid }
	}
	if lo < len(b.ends) && b.ends[lo].block == block { return b.ends[lo].end }
	return 0
}

// Appends a block of `n` records and its `End`, each with a meta of its own, and returns its first record.
// `root` occupies `[0, 1]`, so every container or wrapper block starts at `at >= 2` (never 0); `plan_finish` relies on
// `r.first != nil` to distinguish block indices from leaf records. `type` records the block for reuse when non-nil.
@(private)
plan_block :: proc(b: ^Builder, n: int, type: typeid) -> int {
	at := len(b.records)
	for _ in 0 ..= n {
		if !b_push(b, &b.records, Record{word = NO_KEY, meta = u32(len(b.meta))}) || !b_push(b, &b.meta, Meta{}) {
			return at
		}
	}
	if type != nil {
		b_push(b, &b.blocks, Type_Block{type, at})
	}
	return at
}

// Fills record `at` to read a value of type `ti`, named `name` as a struct's member.
@(private)
fill :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, name: string) {
	if b.err != nil {
		return
	}
	if u64(ti.size) > u64(max(u32)) || u64(ti.align) > u64(max(u32)) {
		refuse_type(b, name)
		return
	}
	m := &b.meta[b.records[at].meta]
	m.type, m.size, m.align = ti.id, u32(ti.size), u32(ti.align)
	if holds_block(ti) {
		m.flags += {.Frees}
	}
	kind := Read_Kind.End
	if ti.id == time.Time || ti.id == Raw {
		b.records[at].kind = .Time if ti.id == time.Time else .Raw
		return
	}
	base := runtime.type_info_base(ti)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Integer:
		kind = int_kind(base)
	case ^runtime.Type_Info_Float:
		if is_platform_float(v) {
			kind = .F32 if base.size == 4 else .F64 if base.size == 8 else .End
		}
	case ^runtime.Type_Info_Boolean:
		kind = .Bool if base.size == 1 else .Bool_Wide
	case ^runtime.Type_Info_String:
		if is_utf8_string(v) {
			kind = .String
		}
	case ^runtime.Type_Info_Struct:
		if is_plain_struct(v) {
			fill_struct(b, at, ti, v)
			return
		}
	case ^runtime.Type_Info_Slice:
		fill_list(b, at, ti, .Slice, v.elem, 0, name)
		return
	case ^runtime.Type_Info_Dynamic_Array:
		fill_list(b, at, ti, .Dynamic, v.elem, 0, name)
		return
	case ^runtime.Type_Info_Array:
		fill_list(b, at, ti, .Array, v.elem, v.count, name)
		return
	case ^runtime.Type_Info_Enumerated_Array:
		if !v.is_sparse {
			fill_list(b, at, ti, .Array, v.elem, v.count, name)
			return
		}
	case ^runtime.Type_Info_Map:
		fill_map(b, at, ti, v, name)
		return
	case ^runtime.Type_Info_Enum:
		if set_enum_meta(b, m, v, name) {
			kind = .Enum
		} else {
			return
		}
	case ^runtime.Type_Info_Bit_Set:
		fill_bit_set(b, at, ti, v, name)
		return
	case ^runtime.Type_Info_Pointer:
		if v.elem != nil {
			fill_wrapper(b, at, ti, .Ptr, v.elem, name)
			return
		}
	case ^runtime.Type_Info_Union:
		fill_union(b, at, ti, v, name)
		return
	}
	if kind == .End {
		refuse_type(b, name)
		return
	}
	b.records[at].kind = kind
}

// Whether a value of `ti` may hold a block a read allocates, in it or in what it holds in place, which is no cycle.
@(private = "file")
holds_block :: proc(ti: ^runtime.Type_Info) -> bool {
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Slice, ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Map, ^runtime.Type_Info_Pointer:
		return true
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< int(v.field_count) {
			if holds_block(v.types[i]) {
				return true
			}
		}
	case ^runtime.Type_Info_Array:
		return holds_block(v.elem)
	case ^runtime.Type_Info_Enumerated_Array:
		return holds_block(v.elem)
	case ^runtime.Type_Info_Union:
		for variant in v.variants {
			if holds_block(variant) {
				return true
			}
		}
	}
	return false
}

// The integer kind of `ti`, `End` for a type that is none the read takes.
@(private = "file")
int_kind :: proc(ti: ^runtime.Type_Info) -> Read_Kind {
	base := runtime.type_info_base(ti)
	if v, ok := base.variant.(^runtime.Type_Info_Integer); ok && is_platform_int(v) {
		switch base.size {
		case 1: return .I8 if v.signed else .U8
		case 2: return .I16 if v.signed else .U16
		case 4: return .I32 if v.signed else .U32
		case 8: return .I64 if v.signed else .U64
		}
	}
	return .End
}

// Refuses the plan for a type no read takes, naming the member `name` that holds it, or the type.
@(private = "file")
refuse_type :: proc(b: ^Builder, name: string) {
	if b.err == nil {
		b.err = tape.Bad_Option{name if name != "" else "type"}
	}
}

// Validates enum base integer kind and sets `m.enum_info` and `.Signed`.
@(private = "file")
set_enum_meta :: #force_inline proc(b: ^Builder, m: ^Meta, e: ^runtime.Type_Info_Enum, name: string) -> bool {
	k := int_kind(e.base)
	if k == .End {
		refuse_type(b, name)
		return false
	}
	m.enum_info = e
	if k <= .I64 {
		m.flags += {.Signed}
	}
	return true
}

@(private = "file")
fill_child_block :: #force_inline proc(b: ^Builder, at: int, type: typeid, elem: ^runtime.Type_Info, stride: u32 = 0) {
	block, made := find_block(b, type)
	if !made {
		block = plan_block(b, 1, type)
		if b.err != nil {
			return
		}
		b.records[block].stride = stride
		fill(b, block, elem, "")
		if b.err != nil {
			return
		}
	}
	b.records[at].first = (^Record)(uintptr(block + 1))
}

// Fills record `at` as a list `kind` of `count` elements of `elem`: its block holds the element's record.
@(private = "file")
fill_list :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, kind: Read_Kind, elem: ^runtime.Type_Info, count: int, name: string) {
	if elem.size == 0 || u64(elem.size) > u64(max(u32)) || u64(elem.align) > u64(max(u32)) || u64(count) > u64(max(u32)) {
		refuse_type(b, name)
		return
	}
	b.records[at].kind = kind
	m := &b.meta[b.records[at].meta]
	m.size, m.align, m.count = u32(elem.size), u32(elem.align), u32(count)
	if !written_whole(elem) {
		m.flags += {.Zeroed}
	}
	fill_child_block(b, at, ti.id, elem, u32(elem.size))
}

// Whether a read of a value of `ti` writes each of its bytes, so a list of them needs no zeroing.
// `Raw` is excluded because container-valued `Raw` writes on close and may abort mid-container.
@(private = "file")
written_whole :: proc(ti: ^runtime.Type_Info) -> bool {
	if ti.id == Raw {
		return false
	}
	if ti.id == time.Time {
		return true
	}
	#partial switch _ in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_Boolean, ^runtime.Type_Info_String, ^runtime.Type_Info_Enum, ^runtime.Type_Info_Slice:
		return true
	}
	return false
}

// Fills record `at` as a wrapper `kind` of `elem`: a pointer, or a `Maybe` whose tag follows its element.
@(private = "file")
fill_wrapper :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, kind: Read_Kind, elem: ^runtime.Type_Info, name: string) {
	if u64(elem.size) > u64(max(u32)) || u64(elem.align) > u64(max(u32)) {
		refuse_type(b, name)
		return
	}
	b.records[at].kind = kind
	m := &b.meta[b.records[at].meta]
	m.size, m.align = u32(elem.size), u32(elem.align)
	fill_child_block(b, at, ti.id, elem)
}

@(private = "file")
fill_union :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Union, name: string) {
	m := &b.meta[b.records[at].meta]
	if len(v.variants) == 1 && !v.no_nil {
		// A `Maybe` of a pointer holds no tag past its bytes: nil is the zero pointer (`tag_offset == ti.size`).
		if v.tag_offset < uintptr(ti.size) {
			m.tag, m.tag_size = u32(v.tag_offset), u8(v.tag_type.size)
		}
		fill_wrapper(b, at, ti, .Maybe, v.variants[0], name)
		return
	}
	if len(v.variants) == 0 || v.tag_type == nil {
		refuse_type(b, name)
		return
	}
	b.records[at].kind = .Union
	m.tag, m.tag_size, m.count = u32(v.tag_offset), u8(v.tag_type.size), u32(len(v.variants))
	if cached, ok := find_union(b, ti.id); ok {
		m.arms = cached
		return
	}
	// The arms are placed and cached before variants are filled, as a variant may reference this or another union.
	first := len(b.arms)
	m.arms = u32(first)
	if err := resize(&b.arms, first + len(v.variants)); err != nil || len(b.arms) < first + len(v.variants) {
		b.err = err if err != nil else .Out_Of_Memory
		return
	}
	if !b_push(b, &b.unions, Union_Arms{ti.id, u32(first)}) {
		return
	}
	taken: Classes
	for variant, i in v.variants {
		block := plan_block(b, 1, nil)
		if b.err != nil {
			return
		}
		fill(b, block, variant, "")
		if b.err != nil {
			return
		}
		classes := classes_of(b, variant)
		if b.err != nil {
			return
		}
		if classes & taken != {} || classes == {} {
			refuse_type(b, name)
			return
		}
		taken += classes
		// A union with no nil numbers its arms from 0, and one with a nil from 1.
		tag := u32(i) if v.no_nil else u32(i + 1)
		b.arms[first + i] = Arm{classes, tag, u32(block + 1)}
	}
}

// The classes of value a read of `ti` takes, tracking active wrapper/union ancestors in `b.visiting` to break cycles.
@(private = "file")
classes_of :: proc(b: ^Builder, ti: ^runtime.Type_Info) -> Classes {
	if ti.id == time.Time {
		return {.String, .Number}
	}
	if ti.id == Raw {
		return {.Bool, .Number, .String, .Object, .Array, .Bytes}
	}
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float:
		return {.Number}
	case ^runtime.Type_Info_Boolean:
		return {.Bool}
	case ^runtime.Type_Info_String:
		return {.String}
	case ^runtime.Type_Info_Enum:
		return {.Number} if b.options.enums == .Int else {.String}
	case ^runtime.Type_Info_Struct, ^runtime.Type_Info_Map:
		return {.Object}
	case ^runtime.Type_Info_Slice:
		return {.Array, .Bytes} if runtime.type_info_base(v.elem).id == u8 else {.Array}
	case ^runtime.Type_Info_Dynamic_Array:
		return {.Array, .Bytes} if runtime.type_info_base(v.elem).id == u8 else {.Array}
	case ^runtime.Type_Info_Array, ^runtime.Type_Info_Enumerated_Array, ^runtime.Type_Info_Bit_Set:
		return {.Array}
	case ^runtime.Type_Info_Pointer:
		if v.elem == nil {
			return {}
		}
		for seen in b.visiting { if seen == ti.id { return {} } }
		if !b_push(b, &b.visiting, ti.id) { return {} }
		defer pop(&b.visiting)
		return classes_of(b, v.elem)
	case ^runtime.Type_Info_Union:
		for seen in b.visiting { if seen == ti.id { return {} } }
		if !b_push(b, &b.visiting, ti.id) { return {} }
		defer pop(&b.visiting)
		c: Classes
		for variant in v.variants {
			c += classes_of(b, variant)
			if b.err != nil { return {} }
		}
		return c
	}
	return {}
}

@(private = "file")
fill_map :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Map, name: string) {
	m := &b.meta[b.records[at].meta]
	m.map_info = v.map_info
	key := runtime.type_info_base(v.key)
	#partial switch k in key.variant {
	case ^runtime.Type_Info_String:
		if is_utf8_string(k) {
			m.key_kind = .String
		}
	case ^runtime.Type_Info_Integer:
		m.key_kind = int_kind(key)
	case ^runtime.Type_Info_Enum:
		if set_enum_meta(b, m, k, name) {
			m.key_kind = .Enum
		} else {
			return
		}
	}
	if m.key_kind == .End {
		refuse_type(b, name)
		return
	}
	if u64(v.value.size) > u64(max(u32)) || u64(v.value.align) > u64(max(u32)) {
		refuse_type(b, name)
		return
	}
	b.records[at].kind = .Map
	m.size, m.align = u32(v.value.size), u32(v.value.align)
	fill_child_block(b, at, ti.id, v.value)
}

@(private = "file")
fill_bit_set :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Bit_Set, name: string) {
	if v.underlying != nil {
		if u, ok := runtime.type_info_base(v.underlying).variant.(^runtime.Type_Info_Integer); ok && !is_platform_int(u) {
			refuse_type(b, name)
			return
		}
	}
	m := &b.meta[b.records[at].meta]
	elem := runtime.type_info_base(v.elem)
	#partial switch e in elem.variant {
	case ^runtime.Type_Info_Enum:
		if !set_enum_meta(b, m, e, name) {
			return
		}
	case ^runtime.Type_Info_Integer:
		if e.signed {
			m.flags += {.Signed}
		}
	case ^runtime.Type_Info_Rune:
		m.flags += {.Signed}
	case:
		refuse_type(b, name)
		return
	}
	span := u64(v.upper) - u64(v.lower)
	if v.upper < v.lower || span >= u64(max(u32)) {
		refuse_type(b, name)
		return
	}
	b.records[at].kind = .Bit_Set
	m.lower, m.count = v.lower, u32(span + 1)
	// Copy only bit-set metadata into the shared `Bit_Elem` record so struct-member flags (`Must`, `name`, `omit_*`) never leak.
	elem_meta := Meta{
		type      = m.type,
		size      = m.size,
		align     = m.align,
		enum_info = m.enum_info,
		lower     = m.lower,
		count     = m.count,
		flags     = m.flags & {.Signed},
	}
	block, made := find_block(b, ti.id)
	if !made {
		block = plan_block(b, 1, ti.id)
		if b.err != nil {
			return
		}
		b.records[block].kind = .Bit_Elem
		b.meta[b.records[block].meta] = elem_meta
	}
	b.records[at].first = (^Record)(uintptr(block + 1))
}
