package typed

import "base:runtime"
import "stury:lib/core/hook"

// A typed read fills an Odin value from a text during the walk, with no document between them. A plan is one type's
// reading as an array of records, which the read's register `b` walks. A struct's block holds one record per member in
// the type's order, then an `End` record, and a list's, a map's or a wrapper's block holds its element's record, then an
// `End` record. `b` points one past the record the next value is read by, so `b[-1]` reads a value and `b[0]` is the
// record whose key a struct expects next.

// What a record reads a value as. The kinds up to `F64` are the ones the hook's hot compares take, and every other kind
// fails them and reaches the cold paths, so a type that holds none of them pays nothing for them.
// The numeric kinds (`.I8..=.I64`, `.U8..=.U64`, `.F32`, `.F64`) must remain contiguous in this exact order; range
// checks across the reader rely on it.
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
@(private)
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
@(private)
Plan_Field :: struct {
	name:     string,
	offset:   uintptr,
	type:     typeid,
	required: bool,
}

// Cursor over a struct's compiled fields inside a `Plan`.
@(private)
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
