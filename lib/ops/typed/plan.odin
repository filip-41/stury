package typed

import "base:runtime"
import "core:time"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// A typed read fills an Odin value from a text during the walk, with no document between them. A plan is one type's
// reading as an array of records, which the read's register `b` walks. A struct's block holds one record per member in
// the type's order, then an `End` record, and a list's, a map's or a wrapper's block holds its element's record, then an
// `End` record. `b` points one past the record the next value is read by, so `b[-1]` reads a value and `b[0]` is the
// record whose key a struct expects next.

// What a record reads a value as. The kinds up to `F64` are the ones the hook's hot compares take, and every other kind
// fails them and reaches the cold paths, so a type that holds none of them pays nothing for them.
// The numeric kinds (`.I8..=.I64`, `.U8..=.U64`, `.F32`, `.F64`) must remain contiguous in this exact order; range
// checks in `read.odin`, `stores.odin`, and `cold.odin` rely on it.
@(private)
Read_Kind :: enum u8 {
	End, // the end of a block: no key matches it and no value is read by it
	Struct,
	Required, // a struct with `required` members, opened as a struct is and closed through the check
	Slice,
	Dynamic,
	String,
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
	Array, // a fixed or enumerated array, read in place
	Map,
	Enum,
	Bit_Set,
	Bit_Elem, // an element of the `Bit_Set` whose block holds it
	Bool_Wide, // `b16`, `b32` and `b64`
	Maybe, // its element in place, then its tag
	Ptr, // its element, allocated when the pointer is nil
	Union,
	Raw, // the value's text as written
	Time, // `time.Time` from a date-time with an offset
	Dead, // the record a refused read reads every token by, which takes every token to a cold path
	Position, // the record the elements of an array a struct reads by position go through, to its members in turn
}

#assert(int(Read_Kind.I64) - int(Read_Kind.I8) == 3)
#assert(int(Read_Kind.U8) == int(Read_Kind.I64) + 1)
#assert(int(Read_Kind.U64) - int(Read_Kind.U8) == 3)
#assert(int(Read_Kind.F32) == int(Read_Kind.U64) + 1)
#assert(int(Read_Kind.F64) == int(Read_Kind.F32) + 1)

// One plan record. `expected` sits at offset 0 so `.Expects` walks cast `b` directly to `^hook.Expected_Key`.
// `first` is the `b` a container's value starts its block with, `offset` the member's byte offset in its struct,
// `stride` what a value moves `c` by (the element size in a list, 0 elsewhere), `meta` the index in `Plan.meta`,
// `kind` how the value is read, and `key_size`/`key_off` locate the pre-encoded JSON `"name":` in `Plan.strings`.
@(private)
Record :: struct {
	using expected: hook.Expected_Key,
	first:          ^Record,
	offset:         u32,
	stride:         u32,
	meta:           u32,
	kind:           Read_Kind,
	key_size:       u8,  // length of pre-encoded JSON `"name":` in `Plan.strings[key_off:]` when clean ASCII & non-omittable; 0 = slow path
	key_off:        u16, // byte offset in `Plan.strings` where `"name":` starts
}

#assert(offset_of(Record, expected) == 0)
#assert(size_of(Record) == hook.EXPECTED_STRIDE)

@(private)
NO_KEY :: hook.NO_EXPECTED_KEY

@(private)
Meta_Flag :: enum u8 {
	Zeroed,     // a list whose new elements start zeroed, as their readers may leave bytes unwritten
	Frees,      // a value of the record may hold a block: a string, a list, a map or a pointer, or one in place
	Must,       // a `required` member
	Omit_Empty, // a member a write leaves out when its value is empty (`omitempty`)
	Omit_Unset, // a member a write leaves out when it is a nil pointer, `Maybe` or union (`omitunset`)
	Signed,     // a signed `.Enum`, enum-keyed `.Map`, or integer/enum/rune `.Bit_Set`
	Unspelled,  // for a struct's meta: whether any member key requires decoding (`word == NO_KEY`)
	Has_Omit,   // for a struct's `End` and record meta: whether any member has `omitempty` or `omitunset`
}

@(private)
Meta_Flags :: bit_set[Meta_Flag; u8]

// What only the cold paths read of a record, indexed by `Record.meta`.
@(private)
Meta :: struct {
	name:      string, // a member's key, empty for any other record
	field:     string, // a member's Odin name, which outlives the plan
	type:      typeid,
	enum_info: ^runtime.Type_Info_Enum, // an `Enum`'s, a `Bit_Set`'s of enum elements, a `Map`'s enum key's
	map_info:  ^runtime.Map_Info,
	lower:     i64, // a `Bit_Set`'s lowest element
	len_mask:  u64, // for a struct's `End` and record meta: bit `min(len(name), 63)` set per member key length
	size:      u32, // the value's size, a list's element size
	align:     u32,
	count:     u32, // a fixed array's length, a struct's members, a `Bit_Set`'s bits, a union's arms
	tag:       u32, // a `Maybe`'s or `Union`'s tag offset
	slots:     u32, // a struct's member table in `Plan.slots`, `slots_n` long, a power of two
	slots_n:   u32,
	arms:      u32, // a union's first arm in `Plan.arms`
	required:  u32, // a struct's: one past its last `required` member
	solo:      u32, // a member's solo pair in `Plan.records`, its copy and an `End`, by the pair's `End`
	tag_size:  u8,  // a `Union`'s or `Maybe`'s tag bytes
	key_kind:  Read_Kind, // a `Map`'s key: `String`, an integer kind or `Enum`
	flags:     Meta_Flags,
}

when size_of(uintptr) == 8 {
	#assert(size_of(Meta) == 112)
}

// A union's arm: the classes of value it takes and its tag value, its block's `b`.
@(private)
Arm :: struct {
	classes: Classes,
	tag:     u32,
	first:   u32,
}

// The classes of value a union picks its arm by.
@(private)
Class :: enum u8 {
	Bool,
	Number,
	String,
	Object,
	Array,
	Bytes, // a byte string, which a list of `u8` takes
}

@(private)
Classes :: bit_set[Class; u8]

// A value's text as written, its quotes and brackets included, which a read keeps whatever the value is.
Raw :: distinct string

// How a plan spells an enum: by a member's name, or by its value.
Enum_Spelling :: enum u8 {
	Name,
	Int,
}

// How a member with no name of its own in its tag is spelled from its Odin name.
Rename :: enum u8 {
	None,
	Camel,     // `lastName`
	Pascal,    // `LastName`
	Kebab,     // `last-name`
	Screaming, // `LAST_NAME`
	Snake,     // `last_name`
}

// How a format spells a struct member's key before the write: the bytes `name` takes, or 0 for a name the format's own
// key writer spells. `dst` is nil to measure, else exactly that many bytes to fill. The plan stores each spelled key
// once, so a write copies it.
Key_Encoder :: proc "contextless" (name: string, dst: []u8) -> int

Plan_Options :: struct {
	enums:  Enum_Spelling,
	rename: Rename,
	keys:   Key_Encoder, // nil for none
}

// A type's reading for the formats whose tags are read under `tag`. The caller owns it: `plan_make` builds it and
// `plan_destroy` frees it. It is only read by a read, so any number of reads on any threads may share it. It is not
// copied, since a copy and the original free the same memory.
Plan :: struct {
	records:   []Record,
	meta:      []Meta,
	slots:     []u32, // the structs' member tables, a member's index plus one by its key's hash, 0 for an empty slot
	arms:      []Arm,
	root:      ^Record, // the `b` the read starts with
	type:      typeid,
	size:      int, // the bytes of a value of `type`
	tag:       string, // the struct tag key the members' names were read under
	options:   Plan_Options,
	strings:   []u8, // plan-owned key bytes: renamed/unescaped names, plus the keys `Plan_Options.keys` spelled and a 16-byte pad after them
	allocator: runtime.Allocator,
}

// The tag key every format reads where a member has no tag under the format's own.
@(private = "file")
SHARED_TAG :: "stury"

// Frees what `plan` holds and leaves it zero.
plan_destroy :: proc(plan: ^Plan) {
	if plan == nil {
		return
	}
	a := plan.allocator
	delete(plan.records, a)
	delete(plan.meta, a)
	delete(plan.slots, a)
	delete(plan.arms, a)
	delete(plan.strings, a)
	plan^ = {}
}

// One struct member described by a compiled `Plan`.
Plan_Field :: struct {
	name:     string,
	offset:   uintptr,
	type:     typeid,
	required: bool,
}

// Cursor over a struct's compiled fields inside a `Plan`.
Plan_Struct_Cursor :: struct {
	plan:  ^Plan,
	first: int,
	count: int,
}

// Locates a compiled struct type inside `plan`.
plan_find_struct :: proc "contextless" (plan: ^Plan, tid: typeid) -> (cursor: Plan_Struct_Cursor, ok: bool) {
	if plan == nil || len(plan.records) == 0 {
		return {}, false
	}
	base := uintptr(raw_data(plan.records))
	for &r in plan.records {
		if (r.kind == .Struct || r.kind == .Required) && plan.meta[r.meta].type == tid {
			first := int((uintptr(r.first) - base) / size_of(Record))
			return {plan = plan, first = first, count = int(plan.meta[r.meta].count)}, true
		}
	}
	return {}, false
}

// Returns the `idx`-th field of a struct cursor returned by `plan_find_struct`.
plan_struct_field :: #force_inline proc "contextless" (c: Plan_Struct_Cursor, idx: int) -> Plan_Field {
	mr := &c.plan.records[c.first + idx]
	mm := &c.plan.meta[mr.meta]
	return {
		name     = mm.name,
		offset   = uintptr(mr.offset),
		type     = mm.type,
		required = .Must in mm.flags,
	}
}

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
@(private = "file")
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
@(private = "file")
Struct_End :: struct { block, end: int }
@(private = "file")
Union_Arms :: struct { type: typeid, arms: u32 }
@(private = "file")
Spelled :: struct { at, lo, n: int }

@(private = "file")
b_push :: #force_inline proc(b: ^Builder, list: ^[dynamic]$T, x: T) -> bool {
	if added, err := append(list, x); err != nil || added == 0 {
		b.err = err if err != nil else .Out_Of_Memory
		return false
	}
	return true
}

@(private = "file")
find_block :: proc(b: ^Builder, type: typeid) -> (int, bool) {
	for e in b.blocks { if e.type == type { return e.at, true } }
	return 0, false
}

@(private = "file")
find_union :: proc(b: ^Builder, type: typeid) -> (u32, bool) {
	for e in b.unions { if e.type == type { return e.arms, true } }
	return 0, false
}

@(private = "file")
find_end :: proc(b: ^Builder, block: int) -> int {
	for e in b.ends { if e.block == block { return e.end } }
	return 0
}

// Appends a block of `n` records and its `End`, each with a meta of its own, and returns its first record.
// `root` occupies `[0, 1]`, so every container or wrapper block starts at `at >= 2` (never 0); `plan_finish` relies on
// `r.first != nil` to distinguish block indices from leaf records. `type` records the block for reuse when non-nil.
@(private = "file")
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
@(private = "file")
fill :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, name: string) {
	if b.err != nil {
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
		fill_list(b, at, ti, .Slice, v.elem, 0)
		return
	case ^runtime.Type_Info_Dynamic_Array:
		fill_list(b, at, ti, .Dynamic, v.elem, 0)
		return
	case ^runtime.Type_Info_Array:
		fill_list(b, at, ti, .Array, v.elem, v.count)
		return
	case ^runtime.Type_Info_Enumerated_Array:
		if !v.is_sparse {
			fill_list(b, at, ti, .Array, v.elem, v.count)
			return
		}
	case ^runtime.Type_Info_Map:
		fill_map(b, at, ti, v)
		return
	case ^runtime.Type_Info_Enum:
		if k := int_kind(v.base); k != .End {
			m.enum_info = v
			if k <= .I64 {
				m.flags += {.Signed}
			}
			kind = .Enum
		}
	case ^runtime.Type_Info_Bit_Set:
		fill_bit_set(b, at, ti, v)
		return
	case ^runtime.Type_Info_Pointer:
		if v.elem != nil {
			fill_wrapper(b, at, ti, .Ptr, v.elem)
			return
		}
	case ^runtime.Type_Info_Union:
		fill_union(b, at, ti, v)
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

// Fills record `at` as a list `kind` of `count` elements of `elem`: its block holds the element's record.
@(private = "file")
fill_list :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, kind: Read_Kind, elem: ^runtime.Type_Info, count: int) {
	if elem.size == 0 {
		refuse_type(b, "")
		return
	}
	b.records[at].kind = kind
	m := &b.meta[b.records[at].meta]
	m.size, m.align, m.count = u32(elem.size), u32(elem.align), u32(count)
	if !written_whole(elem) {
		m.flags += {.Zeroed}
	}
	block, made := find_block(b, ti.id)
	if !made {
		block = plan_block(b, 1, ti.id)
		if b.err != nil {
			return
		}
		b.records[block].stride = u32(elem.size)
		fill(b, block, elem, "")
		if b.err != nil {
			return
		}
	}
	b.records[at].first = (^Record)(uintptr(block + 1))
}

// Whether a read of a value of `ti` writes each of its bytes, so a list of them needs no zeroing.
// `Raw` is excluded because container-valued `Raw` writes on close and may abort mid-container.
@(private = "file")
written_whole :: proc(ti: ^runtime.Type_Info) -> bool {
	if ti.id == Raw {
		return false
	}
	#partial switch _ in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_Boolean, ^runtime.Type_Info_String, ^runtime.Type_Info_Enum, ^runtime.Type_Info_Slice:
		return true
	}
	return false
}

// Fills record `at` as a wrapper `kind` of `elem`: a pointer, or a `Maybe` whose tag follows its element.
@(private = "file")
fill_wrapper :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, kind: Read_Kind, elem: ^runtime.Type_Info) {
	b.records[at].kind = kind
	m := &b.meta[b.records[at].meta]
	m.size, m.align = u32(elem.size), u32(elem.align)
	block, made := find_block(b, ti.id)
	if !made {
		block = plan_block(b, 1, ti.id)
		if b.err != nil {
			return
		}
		fill(b, block, elem, "")
		if b.err != nil {
			return
		}
	}
	b.records[at].first = (^Record)(uintptr(block + 1))
}

@(private = "file")
fill_union :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Union) {
	m := &b.meta[b.records[at].meta]
	if len(v.variants) == 1 && !v.no_nil {
		// A `Maybe` of a pointer holds no tag past its bytes: nil is the zero pointer (`tag_offset == ti.size`).
		if v.tag_offset < uintptr(ti.size) {
			m.tag, m.tag_size = u32(v.tag_offset), u8(v.tag_type.size)
		}
		fill_wrapper(b, at, ti, .Maybe, v.variants[0])
		return
	}
	if len(v.variants) == 0 || v.tag_type == nil {
		refuse_type(b, "")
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
		clear(&b.visiting)
		classes := classes_of(b, variant)
		if b.err != nil {
			return
		}
		if classes & taken != {} || classes == {} {
			refuse_type(b, "")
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
		return {.String}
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
fill_map :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Map) {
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
		if ik := int_kind(k.base); ik != .End {
			m.key_kind, m.enum_info = .Enum, k
			if ik <= .I64 {
				m.flags += {.Signed}
			}
		}
	}
	if m.key_kind == .End {
		refuse_type(b, "")
		return
	}
	b.records[at].kind = .Map
	m.size, m.align = u32(v.value.size), u32(v.value.align)
	block, made := find_block(b, ti.id)
	if !made {
		block = plan_block(b, 1, ti.id)
		if b.err != nil {
			return
		}
		fill(b, block, v.value, "")
		if b.err != nil {
			return
		}
	}
	b.records[at].first = (^Record)(uintptr(block + 1))
}

@(private = "file")
fill_bit_set :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Bit_Set) {
	m := &b.meta[b.records[at].meta]
	elem := runtime.type_info_base(v.elem)
	#partial switch e in elem.variant {
	case ^runtime.Type_Info_Enum:
		m.enum_info = e
		if b_int, ok := runtime.type_info_base(e.base).variant.(^runtime.Type_Info_Integer); ok && b_int.signed {
			m.flags += {.Signed}
		}
	case ^runtime.Type_Info_Integer:
		if e.signed {
			m.flags += {.Signed}
		}
	case ^runtime.Type_Info_Rune:
		m.flags += {.Signed}
	case:
		refuse_type(b, "")
		return
	}
	b.records[at].kind = .Bit_Set
	m.lower, m.count = v.lower, u32(v.upper - v.lower + 1)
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

// A member of a struct as its block reads it: its key, its Odin name, its type and its offset in the outermost struct.
@(private = "file")
Member :: struct {
	name:       string,
	field:      string,
	type:       ^runtime.Type_Info,
	offset:     uintptr,
	lo:         int,
	required:   bool,
	omit_empty: bool,
	omit_unset: bool,
	spelled:    bool, // `name` is a span of `Builder.strings`, which `plan_finish` places
}

// Fills record `at` to read a struct. Each struct type has one block, whose `End` record's meta holds what a read of
// the struct needs: its member count, its last `required` member and its member table. A record of a struct still
// being filled, as a struct that holds itself through a pointer or a list, takes its kind in `plan_finish`.
@(private = "file")
fill_struct :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Struct) {
	b.records[at].kind = .Struct
	if block, made := find_block(b, ti.id); made {
		b.records[at].first = (^Record)(uintptr(block))
		return
	}
	members, merr := make([dynamic]Member, 0, int(v.field_count), b.allocator)
	if merr != nil {
		b.err = merr
		return
	}
	defer delete(members)
	gather_members(b, v, 0, &members)
	if b.err != nil {
		return
	}
	block := plan_block(b, len(members), ti.id)
	if b.err != nil {
		return
	}
	b.records[at].first = (^Record)(uintptr(block))
	if !b_push(b, &b.ends, Struct_End{block, block + len(members)}) {
		return
	}
	end := &b.meta[b.records[block + len(members)].meta]
	n := 4
	for n < 2 * len(members) {
		n *= 2
	}
	end.type, end.count, end.slots, end.slots_n = ti.id, u32(len(members)), u32(len(b.slots)), u32(n)
	if err := resize(&b.slots, len(b.slots) + n); err != nil || len(b.slots) < int(end.slots) + n {
		b.err = err if err != nil else .Out_Of_Memory
		return
	}
	for &member, i in members {
		r := block + i
		m := &b.meta[b.records[r].meta]
		m.field = member.field
		if member.required {
			m.flags += {.Must}
			b.meta[b.records[block + len(members)].meta].required = u32(i + 1)
		}
		if member.omit_empty {
			m.flags += {.Omit_Empty}
		}
		if member.omit_unset {
			m.flags += {.Omit_Unset}
		}
		b.records[r].offset = u32(member.offset)
		if member.spelled {
			if !b_push(b, &b.spelled, Spelled{int(b.records[r].meta), member.lo, len(member.name)}) {
				return
			}
		} else {
			m.name = member.name
		}
		fill(b, r, member.type, member.field)
		if b.err != nil {
			return
		}
	}
}

// Appends the members of struct `v` at `base` to `out`, flattening plain `using` structs unless skipped with `"-"`.
@(private = "file")
gather_members :: proc(b: ^Builder, v: ^runtime.Type_Info_Struct, base: uintptr, out: ^[dynamic]Member) {
	for i in 0 ..< int(v.field_count) {
		name, tag, type, offset := v.names[i], v.tags[i], v.types[i], base + v.offsets[i]
		if inner, ok := using_embedded_struct(v, i); ok {
			if is_skip_tag(b.tag, tag) {
				continue
			}
			gather_members(b, inner, offset, out)
			if b.err != nil {
				return
			}
			continue
		}
		if name == "_" {
			continue
		}
		t, ok := member_tag(b, name, tag)
		if !ok {
			if b.err == nil {
				b.err = tape.Bad_Option{name}
			}
			return
		}
		if t.skip {
			continue
		}
		member := Member{name = t.name, field = name, type = type, offset = offset, lo = t.lo, required = t.required, omit_empty = t.omit_empty, omit_unset = t.omit_unset, spelled = t.spelled}
		if !b_push(b, out, member) {
			return
		}
	}
}

@(private = "file")
is_skip_tag :: proc "contextless" (tag_key, tag: string) -> bool {
	value, found := tag_value(tag, tag_key)
	return found && value == "-"
}

// Parsed struct-member tag metadata without allocation (escaped names keep raw `head` with `escaped = true`).
Tag_Info :: struct {
	head:       string,
	refused:    string,
	found:      bool,
	skip:       bool,
	escaped:    bool,
	required:   bool,
	omit_empty: bool,
	omit_unset: bool,
	unknown:    bool,
	secret:     bool,
	from_stury: bool,
}

// Looks up `tag_key` in struct tag `tag`, falling back to `"stury"` when `tag_key` is absent.
@(require_results)
tag_value :: proc "contextless" (tag, tag_key: string) -> (value: string, found: bool) {
	if value, found = tag_lookup(tag, tag_key); !found && tag_key != SHARED_TAG {
		value, found = tag_lookup(tag, SHARED_TAG)
	}
	return
}

// Parses a member tag under `tag_key` (falling back to `"stury"`): `"-"` sets `skip`, otherwise splits
// `head,flag,...` (honoring `\` escapes in `head`) and trims ASCII whitespace around flags.
// When `allow_model_flags` is true, also recognizes `"unknown"` and `"secret"`.
// Records the first unrecognized flag in `info.refused` and returns `ok = info.refused == ""`.
@(require_results)
tag_parse :: proc "contextless" (tag, tag_key: string, allow_model_flags := false) -> (info: Tag_Info, ok: bool) {
	value, found := tag_lookup(tag, tag_key)
	from_stury := tag_key == SHARED_TAG
	if !found && !from_stury {
		value, found = tag_lookup(tag, SHARED_TAG)
		from_stury = found
	}
	if !found {
		return {}, true
	}
	if value == "-" {
		return {found = true, skip = true, from_stury = from_stury}, true
	}
	info.found = true
	info.from_stury = from_stury
	i := 0
	for ; i < len(value) && value[i] != ','; i += 1 {
		if value[i] == '\\' && i + 1 < len(value) {
			info.escaped = true
			i += 1
		}
	}
	info.head = value[:i]
	flags := value[min(i + 1, len(value)):]
	for len(flags) > 0 {
		k := 0
		for k < len(flags) && flags[k] != ',' {
			k += 1
		}
		lo, hi := 0, k
		for lo < hi && (flags[lo] == ' ' || flags[lo] == '\t' || flags[lo] == '\r' || flags[lo] == '\n') {
			lo += 1
		}
		for hi > lo && (flags[hi - 1] == ' ' || flags[hi - 1] == '\t' || flags[hi - 1] == '\r' || flags[hi - 1] == '\n') {
			hi -= 1
		}
		flag := flags[lo:hi]
		switch flag {
		case "":
		case "omitempty":
			info.omit_empty = true
		case "omitunset":
			info.omit_unset = true
		case "required":
			info.required = true
		case "unknown":
			if allow_model_flags {
				info.unknown = true
			} else if info.refused == "" {
				info.refused = flag
			}
		case "secret":
			if allow_model_flags {
				info.secret = true
			} else if info.refused == "" {
				info.refused = flag
			}
		case:
			if info.refused == "" {
				info.refused = flag
			}
		}
		flags = flags[min(k + 1, len(flags)):]
	}
	return info, info.refused == ""
}

@(private = "file")
Member_Tag :: struct {
	name:       string,
	lo:         int,
	spelled:    bool, // `name` is `Builder.strings[lo:][:len(name)]`
	skip:       bool,
	required:   bool,
	omit_empty: bool,
	omit_unset: bool,
}

// Reads the tag of member `name`: the value under the plan's tag key, or else under `stury`, is `name,flag,flag`, or `-`
// to leave the member out. An empty name keeps the member's own, renamed by `Plan_Options.rename`. In the name a
// backslash makes the byte after it literal. The flags are `required`, and `omitempty` and `omitunset`, which only a
// write reads. False for any other flag (or OOM, with `b.err` set).
@(private = "file")
member_tag :: proc(b: ^Builder, name, tag: string) -> (t: Member_Tag, ok: bool) {
	info, pok := tag_parse(tag, b.tag)
	if !pok {
		return {}, false
	}
	if info.skip {
		return {skip = true}, true
	}
	if len(info.head) > 0 {
		if !info.escaped {
			t.name = info.head
		} else {
			t.lo, t.spelled = len(b.strings), true
			for k := 0; k < len(info.head); k += 1 {
				if info.head[k] == '\\' && k + 1 < len(info.head) {
					k += 1
				}
				if !b_push(b, &b.strings, info.head[k]) {
					return {}, false
				}
			}
			t.name = string(b.strings[t.lo:])
		}
	} else if b.options.rename != .None {
		t.lo, t.spelled = len(b.strings), true
		if err := rename_member(&b.strings, name, b.options.rename); err != nil {
			b.err = err
			return {}, false
		}
		t.name = string(b.strings[t.lo:])
	} else {
		t.name = name
	}
	t.required, t.omit_empty, t.omit_unset = info.required, info.omit_empty, info.omit_unset
	return t, true
}

// The value of key `key` in the struct tag `tag`, written `key:"value"`, with a backslash escaping the byte after it.
tag_lookup :: proc "contextless" (tag, key: string) -> (string, bool) {
	t := tag
	for len(t) > 0 {
		i := 0
		for i < len(t) && t[i] <= ' ' {
			i += 1
		}
		t = t[i:]
		k := 0
		for k < len(t) && t[k] > ' ' && t[k] != ':' && t[k] != '"' {
			k += 1
		}
		if k == 0 || k + 1 >= len(t) || t[k] != ':' || t[k + 1] != '"' {
			return "", false
		}
		name := t[:k]
		t = t[k + 2:]
		e := 0
		for e < len(t) && t[e] != '"' {
			if t[e] == '\\' {
				e += 1
			}
			e += 1
		}
		if e >= len(t) {
			return "", false
		}
		if name == key {
			return t[:e], true
		}
		t = t[e + 1:]
	}
	return "", false
}

// Appends `name` to `out` spelled according to `style`. A name splits into words at each `_` and before each uppercase
// letter that follows a lowercase one.
rename_member :: proc(out: ^[dynamic]u8, name: string, style: Rename) -> runtime.Allocator_Error {
	if style == .None {
		_, err := append(out, ..transmute([]u8)name)
		return err
	}
	first := true
	upper_next := false
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		if c == '_' {
			upper_next = !first
			if style == .Kebab || style == .Snake || style == .Screaming {
				if !first {
					append(out, u8('-') if style == .Kebab else u8('_')) or_return
				}
				upper_next = false
			}
			continue
		}
		word_start := i > 0 && is_upper(c) && is_lower(name[i - 1])
		if word_start {
			switch style {
			case .Kebab:
				append(out, u8('-')) or_return
			case .Snake, .Screaming:
				append(out, u8('_')) or_return
			case .Camel, .Pascal:
				upper_next = true
			case .None:
			}
		}
		switch style {
		case .Camel:
			c = to_upper(c) if upper_next else to_lower(c)
		case .Pascal:
			c = to_upper(c) if upper_next || first else to_lower(c)
		case .Kebab, .Snake:
			c = to_lower(c)
		case .Screaming:
			c = to_upper(c)
		case .None:
		}
		append(out, c) or_return
		first, upper_next = false, false
	}
	return nil
}

@(private = "file")
is_upper :: #force_inline proc "contextless" (c: u8) -> bool {return c >= 'A' && c <= 'Z'}
@(private = "file")
is_lower :: #force_inline proc "contextless" (c: u8) -> bool {return c >= 'a' && c <= 'z'}
@(private = "file")
to_upper :: #force_inline proc "contextless" (c: u8) -> u8 {return c - 32 if is_lower(c) else c}
@(private = "file")
to_lower :: #force_inline proc "contextless" (c: u8) -> u8 {return c + 32 if is_upper(c) else c}

// Validates member uniqueness, builds struct hash tables and expected keys, pre-encodes keys through
// `b.options.keys`, appends solo pairs for out-of-order key matching, shrinks buffers into `p`, and resolves block
// indices into record pointers.
@(private = "file")
plan_finish :: proc(b: ^Builder, p: ^Plan) -> tape.Error {
	for s in b.spelled {
		b.meta[s.at].name = string(b.strings[s.lo:][:s.n])
	}
	for se in b.ends {
		block, end := se.block, se.end
		m := &b.meta[b.records[end].meta]
		table := b.slots[m.slots:][:m.slots_n]
		len_mask := u64(0)
		unspelled := false
		has_omit := false
		for k in 0 ..< int(m.count) {
			member := &b.records[block + k]
			mm := &b.meta[member.meta]
			name := mm.name
			member.expected = hook.expected_key(name)
			len_mask |= u64(1) << min(u64(len(name)), 63)
			unspelled = unspelled || member.word == NO_KEY
			if mm.flags & {.Omit_Empty, .Omit_Unset} != {} {
				has_omit = true
			}
			at := tape.text_hash(transmute([]u8)name) & (m.slots_n - 1)
			for table[at] != 0 {
				if b.meta[b.records[block + int(table[at]) - 1].meta].name == name {
					return tape.Bad_Option{mm.field}
				}
				at = (at + 1) & (m.slots_n - 1)
			}
			table[at] = u32(k + 1)
		}
		m.len_mask = len_mask
		if unspelled {
			m.flags += {.Unspelled}
		}
		if has_omit {
			m.flags += {.Has_Omit}
		}
	}
	if b.options.keys != nil {
		if err := preencode_keys(b); err != nil {
			return err
		}
	}
	for se in b.ends {
		block, end := se.block, se.end
		for k in 0 ..< int(b.meta[b.records[end].meta].count) {
			b.meta[b.records[block + k].meta].solo = u32(len(b.records) + 1)
			if added, err := append(&b.records, b.records[block + k], Record{word = NO_KEY, meta = b.records[end].meta}); err != nil || added < 2 {
				return err if err != nil else .Out_Of_Memory
			}
		}
	}
	shrink(&b.records)
	shrink(&b.meta)
	shrink(&b.slots)
	shrink(&b.arms)
	shrink(&b.strings)
	p.records, p.meta, p.slots, p.arms, p.strings = b.records[:], b.meta[:], b.slots[:], b.arms[:], b.strings[:]
	for s in b.spelled {
		p.meta[s.at].name = string(p.strings[s.lo:][:s.n])
	}
	for &r in p.records {
		if r.kind == .Struct {
			end := p.meta[p.records[find_end(b, int(uintptr(r.first)))].meta]
			m := &p.meta[r.meta]
			m.count, m.required, m.slots, m.slots_n, m.len_mask = end.count, end.required, end.slots, end.slots_n, end.len_mask
			if .Unspelled in end.flags {
				m.flags += {.Unspelled}
			}
			if .Has_Omit in end.flags {
				m.flags += {.Has_Omit}
			}
			r.kind = .Required if end.required > 0 else .Struct
		}
		if r.first != nil {
			r.first = &p.records[int(uintptr(r.first))]
		}
	}
	return nil
}

// Spells the non-omittable struct member keys that `b.options.keys` takes into `b.strings` for fast marshaling,
// reserving upfront so `b.strings` does not move while `b.spelled` spans are read from it.
@(private = "file")
preencode_keys :: proc(b: ^Builder) -> runtime.Allocator_Error {
	encode := b.options.keys
	extra := 0
	for se in b.ends {
		block, end := se.block, se.end
		count := int(b.meta[b.records[end].meta].count)
		for k in 0 ..< count {
			member := &b.records[block + k]
			if b.meta[member.meta].flags & {.Omit_Empty, .Omit_Unset} == {} {
				size := encode(b.meta[member.meta].name, nil)
				member.key_size = u8(size) if size <= int(max(u8)) else 0
				extra += int(member.key_size)
			}
		}
	}
	if extra == 0 {
		return nil
	}
	want := len(b.strings) + extra + 16
	if err := reserve(&b.strings, want); err != nil || cap(b.strings) < want {
		return err if err != nil else .Out_Of_Memory
	}
	for s in b.spelled {
		b.meta[s.at].name = string(b.strings[s.lo:][:s.n])
	}
	any_key := false
	for se in b.ends {
		block, end := se.block, se.end
		count := int(b.meta[b.records[end].meta].count)
		for k in 0 ..< count {
			member := &b.records[block + k]
			m := &b.meta[member.meta]
			size := int(member.key_size)
			if size == 0 {
				continue
			}
			if len(b.strings) > int(max(u16)) {
				member.key_size = 0
				continue
			}
			off := len(b.strings)
			resize(&b.strings, off + size) or_return
			encode(m.name, b.strings[off:][:size])
			member.key_off = u16(off)
			any_key = true
		}
	}
	if any_key {
		pad: [16]u8
		append(&b.strings, ..pad[:]) or_return
	}
	return nil
}

// A JSON-style key, `"name":`, for a name of printable ASCII that needs no escape (identical in UTF-8 and
// `\u`-escaped ASCII modes), which is what a text format with quoted keys gives `Plan_Options.keys`.
quoted_key :: proc "contextless" (name: string, dst: []u8) -> int {
	for c in transmute([]u8)name {
		if c < 0x20 || c >= 0x80 || c == '"' || c == '\\' {
			return 0
		}
	}
	if dst != nil {
		dst[0] = '"'
		copy(dst[1:], name)
		dst[len(name) + 1], dst[len(name) + 2] = '"', ':'
	}
	return len(name) + 3
}

// Reads the `size` bytes at `at` as an unsigned integer.
@(private)
read_size :: #force_inline proc "contextless" (at: uintptr, size: int) -> u64 {
	switch size {
	case 1: return u64((^u8)(at)^)
	case 2: return u64((^u16)(at)^)
	case 4: return u64((^u32)(at)^)
	case 8: return (^u64)(at)^
	}
	return 0
}

// Writes the low `size` bytes of `v` at `at`.
write_size :: #force_inline proc "contextless" (at: uintptr, v: u64, size: int) {
	switch size {
	case 1: (^u8)(at)^ = u8(v)
	case 2: (^u16)(at)^ = u16(v)
	case 4: (^u32)(at)^ = u32(v)
	case 8: (^u64)(at)^ = v
	}
}

// The integer bounds of the integer kinds, indexed by `Read_Kind`.
// `INT_HI[.U64]` is `max(i64)` rather than `max(u64)` because `INT_HI` is only indexed on signed `n.kind == .Int`;
// values in `max(i64)+1 ..= max(u64)` arrive as `n.kind == .Uint` and route through `number_cold` -> `store_integer`.
@(private, rodata)
INT_LO := #partial [Read_Kind]i64 {
	.I8 = i64(min(i8)), .I16 = i64(min(i16)), .I32 = i64(min(i32)), .I64 = min(i64),
	.U8 = 0, .U16 = 0, .U32 = 0, .U64 = 0,
}

@(private, rodata)
INT_HI := #partial [Read_Kind]i64 {
	.I8 = i64(max(i8)), .I16 = i64(max(i16)), .I32 = i64(max(i32)), .I64 = max(i64),
	.U8 = i64(max(u8)), .U16 = i64(max(u16)), .U32 = i64(max(u32)), .U64 = max(i64),
}
