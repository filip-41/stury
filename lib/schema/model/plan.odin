// Compiled type plan (`Type_Plan`) for Odin reflection: structs (including `using` flattening),
// unions, enums, carriers, tags, leaf rules, defaults, coercions, and validators.
// Backed by `mem.Dynamic_Arena` (WASM-clean).
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

// Format-specific fast-key encoder for `dump_direct_raw`: appends the encoded wire key for `name`
// into `dst` and returns its encoded byte length (`1..=255`), or `(0, nil)` if `name` requires
// slow-path emission, or `(0, err)` on allocator failure.
Key_Encoder :: proc(dst: ^[dynamic]u8, name: string) -> (size: u8, err: runtime.Allocator_Error)

@(private)
NO_KEY :: hook.NO_EXPECTED_KEY
@(private)
KEY_MASK :: hook.KEY_MASK

// `Plain_Leaf` marks a member whose value a validate judges in place: its node holds no children, no validator and no
// applicator, and the member has no after-validator.
@(private)
Stream_Field_Flag :: enum u8 {
	Read_Only, Write_Only, Optional, Required, Not_Null,
	Has_Default, Nonzero_Default, Has_After, Has_Unique, Has_Before,
	Omit_Empty, Omit_Unset, Is_Root, Is_Elem, Secret, Plain_Leaf,
}
@(private)
Stream_Field_Flags :: bit_set[Stream_Field_Flag; u16]

// The hot record of a member for the `.Expects` streaming load, one `hook.EXPECTED_STRIDE` apart.
@(private)
Stream_Field :: struct {
	using expected: hook.Expected_Key,
	node:           i32,
	rule_idx:       i32,
	offset:         u32,
	struct_idx:     i32,
	field_idx:      u16,
	flags:          Stream_Field_Flags,
	kind:           Type_Kind,
}
#assert(size_of(Stream_Field) == hook.EXPECTED_STRIDE)

@(private)
Type_Kind :: enum u8 {
	Invalid, Struct, Slice, Dynamic, Array, Fixed_List, Map, Enum, Bit_Set, Maybe, Ptr, Union,
	String, Cstring, Bytes, Bool, Bool_Wide, I8, I16, I32, I64, U8, U16, U32, U64, F32, F64,
	Number_Text, Time, Uuid, Email, Base64, Hex, Decimal, Custom, Raw, Value,
}

@(private)
Type_Node :: struct {
	kind:                                             Type_Kind,
	type:                                             typeid,
	ti:                                               ^runtime.Type_Info,
	size, align, count, tag_size:                     int,
	child, key_node, struct_idx, enum_idx, union_idx: i32,
	custom_idx, rule_idx, elem_field_idx:             i32,
	tag_offset, len_offset:                           uintptr,
	bit_lower:                                        i64,
	no_nil, pure_maybe, has_unique, judged:           bool,
	named_validators:                                 []Named_Validator_Ref,
}

@(private)
Field_Info :: struct {
	odin_name, name:  string,
	offset:           uintptr,
	node, rule_idx:   i32,
	flags:            Stream_Field_Flags,
	make_default:     Make_Default,
	default_data:     rawptr,
	before:           Before_Fn,
	afters:           []Validator,
	named_validators: []Named_Validator_Ref,
}

@(private)
Dump_Field_Flag :: enum u8 {
	Omit_Empty,
	Omit_Unset,
	Optional,
	Secret,
	Read_Only,
}
@(private)
Dump_Field_Flags :: bit_set[Dump_Field_Flag; u8]

// Compact per-member record for direct model dumping, with `.Write_Only` members stripped at compile time.
// A trailing sentinel has `kind == .Invalid` and `key_size == 0`.
@(private)
Dump_Field :: struct {
	offset:    u32,
	node:      i32,
	field_idx: u16,
	key_off:   u16,
	kind:      Type_Kind,
	key_size:  u8,
	flags:     Dump_Field_Flags,
	_pad:      u8,
}
#assert(size_of(Dump_Field) == 16)

@(private)
Struct_Info :: struct {
	type:                                                              typeid,
	name:                                                              string,
	fields:                                                            []Field_Info,
	names:                                                             []string,
	slots:                                                             []u32,
	stream_fields:                                                     []Stream_Field,
	dump_fields:                                                       []Dump_Field,
	encoded_fields:                                                    []Dump_Field,
	req_mask0, def_mask0:                                              u64,
	has_req_hi, has_def_hi, has_fields_set, forbid_extra:              bool,
	has_dump_omit, has_optional, has_secret:                           bool,
	fields_set_offset, capture_offset:                                 uintptr,
	capture_idx, capture_node:                                         i32,
	validators:                                                        []Validator,
}

@(private)
Enum_Info :: struct { type: typeid, ti: ^runtime.Type_Info_Enum, by_name, is_unsigned: bool, names: []string, values: []i64 }
@(private)
Union_Arm :: struct { name: string, tag_value: i64, node: i32, is_struct: bool }
@(private)
Union_Info :: struct { type: typeid, mode: Union_Mode, tag_key: string, no_nil: bool, tag_offset: uintptr, tag_size: int, arms: []Union_Arm }

@(private)
Type_Plan :: struct {
	// Lazily built format-specific fast-key slab pointer (offset 0 so `ldar x, [plan]` needs no address add).
	// `nil` = unbuilt or unavailable; non-nil (published with Release store) = ready (`&EMPTY_ENCODED_KEYS[0]` when empty).
	encoded_keys_ptr: [^]u8,
	root:             i32,
	nodes:            []Type_Node,
	structs:          []Struct_Info,
	enums:            []Enum_Info,
	unions:           []Union_Info,
	customs:          []Custom_Of,
	rule_sets:        []rules.Rules,
	leaves:           []rules.Leaf,
	root_field:       Stream_Field,
	elem_fields:      []Stream_Field,
	wire_keys:        []u8, // clean ASCII struct wire names (1..=252 bytes each, 16-byte tail pad for fast copies)
	can_stream, has_validators, has_secrets, has_named_validators: bool,
	has_capture, has_dump_omit, has_optional:                      bool,
	arena:            mem.Dynamic_Arena,
	arena_ready:      bool,
	encoded_keys_mu:  sync.Mutex, // cold lock guarding lazy one-time `encoded_keys_ptr` build (off the hot cacheline)
	encoded_keys_bad: bool,       // guarded by `encoded_keys_mu`: true once build failed so callers skip retry
}

@(private)
type_plan_destroy :: proc(p: ^Type_Plan) {
	if p == nil { return }
	if p.arena_ready { mem.dynamic_arena_destroy(&p.arena) }
	p^ = {}
}

@(private)
Plan_Builder :: struct {
	reg: ^Registry, validators: ^Validator_Registry, defer_validators: bool, tag: string, defaults: []Default_Of,
	arena, scratch: runtime.Allocator,
	nodes: [dynamic]Type_Node, structs: [dynamic]Struct_Info, enums: [dynamic]Enum_Info, unions: [dynamic]Union_Info,
	customs: [dynamic]Custom_Of, rule_sets: [dynamic]rules.Rules, leaves: [dynamic]rules.Leaf,
	programs: rules.Programs, type_cache: map[typeid]i32, err: Error,
}

@(private)
b_push :: #force_inline proc(b: ^Plan_Builder, list: ^[dynamic]$T, x: T) -> bool {
	if _, err := append(list, x); err != nil { b.err = err; return false }
	return true
}

@(private)
build_type_plan :: proc(reg: ^Registry, T: typeid, tag: string, defaults: []Default_Of, validators: ^Validator_Registry, defer_validators: bool, allocator, scratch: runtime.Allocator) -> (p: Type_Plan, err: Error) {
	p.arena_ready = true
	mem.dynamic_arena_init(&p.arena, allocator, allocator)
	arena := mem.dynamic_arena_allocator(&p.arena)
	defer if err != nil { type_plan_destroy(&p) }
	custom_cycle(reg) or_return

	b := Plan_Builder{reg = reg, validators = validators, defer_validators = defer_validators, tag = tag, defaults = defaults, arena = arena, scratch = scratch}
	b.nodes.allocator, b.structs.allocator, b.enums.allocator = scratch, scratch, scratch
	b.unions.allocator, b.customs.allocator, b.rule_sets.allocator, b.leaves.allocator = scratch, scratch, scratch, scratch
	b.programs = make(rules.Programs, 16, scratch) or_return
	b.type_cache = make(map[typeid]i32, 32, scratch) or_return
	if reg != nil { for c in reg.customs { append(&b.customs, c) or_return } }

	p.root = compile_type_node(&b, type_info_of(T))
	if b.err != nil { return p, b.err }
	p.nodes, p.structs, p.enums, p.unions = slice.clone(b.nodes[:], arena) or_return, slice.clone(b.structs[:], arena) or_return, slice.clone(b.enums[:], arena) or_return, slice.clone(b.unions[:], arena) or_return
	p.customs, p.rule_sets, p.leaves = slice.clone(b.customs[:], arena) or_return, slice.clone(b.rule_sets[:], arena) or_return, slice.clone(b.leaves[:], arena) or_return
	finalize_stream_plan(&p, arena, scratch) or_return
	return p, nil
}

@(private = "file")
is_bytes_type :: proc(ti: ^runtime.Type_Info) -> bool {
	cur := ti
	for cur != nil {
		if builtin_carrier_kind(cur) != .Invalid { return false }
		base := runtime.type_info_base(cur)
		#partial switch v in base.variant {
		case ^runtime.Type_Info_Pointer:
			cur = v.elem
		case ^runtime.Type_Info_Union:
			if len(v.variants) == 1 && !v.no_nil { cur = v.variants[0] } else { return false }
		case ^runtime.Type_Info_Slice:
			return v.elem.id == u8 && base.id == []u8
		case:
			return false
		}
	}
	return false
}

@(private)
compile_rule_leaf :: proc(b: ^Plan_Builder, r: rules.Rules, ti: ^runtime.Type_Info) -> i32 {
	if r == {} { return 0 }
	want_kinds := rules.Kinds{.Bytes} if is_bytes_type(ti) else rules.EVERY_KIND
	for existing, i in b.rule_sets {
		if existing == r && b.leaves[i].kinds == want_kinds { return i32(i + 1) }
	}
	cloned, cerr := clone_rules(r, b.arena); if cerr != nil { b.err = cerr; return 0 }
	dummy := rules.Node{kinds = want_kinds, rules = cloned, array = -1, object = -1}
	leaf, refused, lerr := rules.leaf_of(&dummy, {}, b.arena, &b.programs, b.scratch)
	if lerr != nil { b.err = lerr; return 0 }
	if refused != "" { b.err = Model_Error{kind = .Bad_Tag, want = {ti.id if ti != nil else nil, refused}}; return 0 }
	if !b_push(b, &b.rule_sets, cloned) || !b_push(b, &b.leaves, leaf) { return 0 }
	return i32(len(b.rule_sets))
}

@(private)
clone_rules :: proc(r: rules.Rules, a: runtime.Allocator) -> (out: rules.Rules, err: runtime.Allocator_Error) {
	out = r
	for s in ([?]^string{&out.minimum, &out.maximum, &out.multiple_of, &out.pattern, &out.format}) { if len(s^) > 0 { s^ = strings.clone(s^, a) or_return } }
	return out, nil
}

@(private)
collect_type_rules :: proc(b: ^Plan_Builder, ti: ^runtime.Type_Info, mr: ^Member_Rule) -> bool {
	subject := subject_of(ti, b.reg)
	path: Kind_Path
	for cur := ti; cur != nil; cur = held_next(cur, &path) {
		carrier := carried(b.reg, cur.id)
		if c, is_c := carrier_of(carrier); is_c && !read_tag(c.tag, subject, false, mr, b.scratch) { return false }
		if b.reg != nil { for x in b.reg.types { if (x.type == cur.id || x.type == carrier) && !read_tag(x.tag, subject, false, mr, b.scratch) { return false } } }
	}
	return true
}

@(private)
compile_named_validators :: proc(b: ^Plan_Builder, names: []string, owner: typeid, ptr: string) -> []Named_Validator_Ref {
	if len(names) == 0 { return nil }
	refs, aerr := make([]Named_Validator_Ref, len(names), b.arena); if aerr != nil { b.err = aerr; return nil }
	reg_vr := &b.reg.named_validators if b.reg != nil else nil
	for name, i in names {
		nv, found := resolve_named_validator(b.validators, reg_vr, name)
		if !found && !b.defer_validators { b.err = Model_Error{kind = .Missing_Validator, pointer = ptr, want = {owner, name}}; return nil }
		cloned, cerr := strings.clone(name, b.arena); if cerr != nil { b.err = cerr; return nil }
		if found { nv.name = cloned }
		refs[i] = {cloned, nv, found}
	}
	return refs
}

@(private)
compile_type_node :: proc(b: ^Plan_Builder, ti: ^runtime.Type_Info) -> i32 {
	if b.err != nil || ti == nil { return -1 }
	if existing, ok := b.type_cache[ti.id]; ok { return existing }

	idx := i32(len(b.nodes))
	if !b_push(b, &b.nodes, Type_Node{type = ti.id, ti = ti, size = ti.size, align = ti.align, child = -1, key_node = -1, struct_idx = -1, enum_idx = -1, union_idx = -1, custom_idx = -1, elem_field_idx = -1}) { return -1 }
	if _, merr := map_insert(&b.type_cache, ti.id, idx); merr != nil { b.err = merr; return idx }

	type_mr: Member_Rule
	if !collect_type_rules(b, ti, &type_mr) { b.err = Model_Error{kind = .Bad_Tag, want = {ti.id, type_mr.refused}}; return idx }
	if type_mr.rules != {} {
		ridx := compile_rule_leaf(b, type_mr.rules, ti); if b.err != nil { return idx }
		b.nodes[idx].rule_idx, b.nodes[idx].has_unique = ridx, type_mr.rules.unique
	}
	if len(type_mr.validators) > 0 {
		refs := compile_named_validators(b, type_mr.validators[:], ti.id, ""); if b.err != nil { return idx }
		b.nodes[idx].named_validators = refs
	}

	for &c, ci in b.customs {
		if c.type == ti.id {
			cidx := compile_type_node(b, type_info_of(c.carrier))
			if b.err == nil { b.nodes[idx].kind, b.nodes[idx].custom_idx, b.nodes[idx].child = .Custom, i32(ci), cidx }
			return idx
		}
	}
	if ck := builtin_carrier_kind(ti); ck != .Invalid { b.nodes[idx].kind = ck; return idx }

	base := runtime.type_info_base(ti); tn := &b.nodes[idx]
	#partial switch v in base.variant {
	case ^runtime.Type_Info_String:
		if typed.is_utf8_string(v) { tn.kind = .String } else if typed.is_utf8_cstring(v) { tn.kind = .Cstring }
	case ^runtime.Type_Info_Boolean: tn.kind = .Bool if base.size == 1 else .Bool_Wide
	case ^runtime.Type_Info_Integer:
		if typed.is_platform_int(v) && base.size <= 8 && (base.size & (base.size - 1)) == 0 {
			log2 := 0 if base.size == 1 else (1 if base.size == 2 else (2 if base.size == 4 else 3))
			tn.kind = Type_Kind(int(Type_Kind.I8 if v.signed else Type_Kind.U8) + log2)
		}
	case ^runtime.Type_Info_Float:
		if typed.is_platform_float(v) && (base.size == 4 || base.size == 8) { tn.kind = .F32 if base.size == 4 else .F64 }
	case ^runtime.Type_Info_Slice:
		if v.elem.id == u8 && base.id == []u8 { tn.kind = .Bytes } else { c := compile_type_node(b, v.elem); b.nodes[idx].kind, b.nodes[idx].child = .Slice, c }
	case ^runtime.Type_Info_Dynamic_Array: c := compile_type_node(b, v.elem); b.nodes[idx].kind, b.nodes[idx].child = .Dynamic, c
	case ^runtime.Type_Info_Array:         c := compile_type_node(b, v.elem); b.nodes[idx].kind, b.nodes[idx].child, b.nodes[idx].count = .Array, c, v.count
	case ^runtime.Type_Info_Enumerated_Array:
		if !v.is_sparse { c := compile_type_node(b, v.elem); b.nodes[idx].kind, b.nodes[idx].child, b.nodes[idx].count = .Array, c, v.count }
	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		c := compile_type_node(b, v.elem); b.nodes[idx].kind, b.nodes[idx].child, b.nodes[idx].count, b.nodes[idx].len_offset = .Fixed_List, c, v.capacity, v.len_offset
	case ^runtime.Type_Info_Pointer:
		if v.elem == nil { b.err = Model_Error{kind = .Unsupported, want = {ti.id, "rawptr"}}; return idx }
		c := compile_type_node(b, v.elem); b.nodes[idx].kind, b.nodes[idx].child = .Ptr, c
	case ^runtime.Type_Info_Map:
		kn, vn := compile_type_node(b, v.key), compile_type_node(b, v.value); if b.err != nil { return idx }
		if kk := b.nodes[kn].kind; kk != .String && kk != .Cstring && kk != .Enum && !(kk >= .I8 && kk <= .U64) { b.err = Model_Error{kind = .Unsupported, want = {ti.id, "map key"}}; return idx }
		b.nodes[idx].kind, b.nodes[idx].key_node, b.nodes[idx].child = .Map, kn, vn
	case ^runtime.Type_Info_Enum: eidx := compile_enum(b, ti, v^); b.nodes[idx].kind, b.nodes[idx].enum_idx = .Enum, eidx
	case ^runtime.Type_Info_Bit_Set:
		tn.kind, tn.bit_lower, tn.count = .Bit_Set, v.lower, int(v.upper - v.lower + 1)
		if e, is_enum := runtime.type_info_base(v.elem).variant.(^runtime.Type_Info_Enum); is_enum { b.nodes[idx].enum_idx = compile_enum(b, v.elem, e^) }
	case ^runtime.Type_Info_Union:
		tag_sz := v.tag_type.size if v.tag_type != nil else 0
		if len(v.variants) == 1 && !v.no_nil {
			c := compile_type_node(b, v.variants[0])
			b.nodes[idx].kind, b.nodes[idx].child, b.nodes[idx].tag_offset, b.nodes[idx].tag_size = .Maybe, c, v.tag_offset, tag_sz
			b.nodes[idx].pure_maybe = reflect.type_info_union_is_pure_maybe(v^)
		} else {
			uidx := compile_union(b, ti, v^)
			b.nodes[idx].kind, b.nodes[idx].union_idx, b.nodes[idx].no_nil, b.nodes[idx].tag_offset, b.nodes[idx].tag_size = .Union, uidx, v.no_nil, v.tag_offset, tag_sz
		}
	case ^runtime.Type_Info_Struct:
		if !typed.is_plain_struct(v) { b.err = Model_Error{kind = .Unsupported, want = {ti.id, "raw_union/soa"}}; return idx }
		sidx := compile_struct(b, ti, v); b.nodes[idx].kind, b.nodes[idx].struct_idx = .Struct, sidx
	}
	if b.nodes[idx].kind == .Invalid && b.err == nil { b.err = Model_Error{kind = .Unsupported, want = {ti.id, type_name_short(ti)}} }
	return idx
}

@(private)
compile_enum :: proc(b: ^Plan_Builder, ti: ^runtime.Type_Info, v: runtime.Type_Info_Enum) -> i32 {
	for e, i in b.enums { if e.type == ti.id { return i32(i) } }
	names, nerr := make([]string, len(v.names), b.arena)
	vals, verr := make([]i64, len(v.values), b.arena)
	if nerr != nil || verr != nil { b.err = nerr if nerr != nil else verr; return -1 }
	for name, i in v.names { names[i], vals[i] = name, i64(v.values[i]) }
	by_name := true
	if b.reg != nil { en_err: runtime.Allocator_Error; by_name, en_err = enum_names(b.reg, ti.id, names, b.arena); if en_err != nil { b.err = en_err; return -1 } }
	if by_name {
		seen, serr := make(map[string]struct{}, len(names), b.scratch); if serr != nil { b.err = serr; return -1 }
		for name in names {
			if name in seen { b.err = Model_Error{kind = .Bad_Tag, want = {ti.id, name}}; return -1 }
			seen[name] = {}
		}
	}
	base_iv, _ := runtime.type_info_base(v.base).variant.(^runtime.Type_Info_Integer)
	eidx := i32(len(b.enums))
	if !b_push(b, &b.enums, Enum_Info{ti.id, runtime.type_info_base(ti).variant.(^runtime.Type_Info_Enum), by_name, base_iv != nil && !base_iv.signed, names, vals}) { return -1 }
	return eidx
}

@(private)
compile_union :: proc(b: ^Plan_Builder, ti: ^runtime.Type_Info, v: runtime.Type_Info_Union) -> i32 {
	mode, tag_key := union_rule_of(b.reg, ti.id)
	arms, aerr := make([]Union_Arm, len(v.variants), b.arena); if aerr != nil { b.err = aerr; return -1 }
	for arm_ti, i in v.variants {
		arm_node := compile_type_node(b, arm_ti); if b.err != nil { return -1 }
		arm_name := ""; if named, ok := arm_ti.variant.(^runtime.Type_Info_Named); ok { arm_name = named.name }
		_, is_st := runtime.type_info_base(arm_ti).variant.(^runtime.Type_Info_Struct)
		// A tagged object loads only into a struct arm, so a union arm would be described wider than it loads.
		if _, is_un := runtime.type_info_base(arm_ti).variant.(^runtime.Type_Info_Union); is_un && mode == .Tag && len(tag_key) > 0 { b.err = Model_Error{kind = .Unsupported, want = {ti.id, "union arm of a tagged union"}}; return -1 }
		arms[i] = {arm_name, i64(i) if v.no_nil else i64(i + 1), arm_node, is_st}
	}
	tag_cp := ""
	if len(tag_key) > 0 { cerr: runtime.Allocator_Error; tag_cp, cerr = strings.clone(tag_key, b.arena); if cerr != nil { b.err = cerr; return -1 } }
	uidx := i32(len(b.unions))
	if !b_push(b, &b.unions, Union_Info{ti.id, mode, tag_cp, v.no_nil, v.tag_offset, v.tag_type.size if v.tag_type != nil else 0, arms}) { return -1 }
	return uidx
}

@(private)
compile_struct :: proc(b: ^Plan_Builder, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Struct) -> i32 {
	sidx := i32(len(b.structs))
	sname := ""; if named, ok := ti.variant.(^runtime.Type_Info_Named); ok { sname = named.name }
	if !b_push(b, &b.structs, Struct_Info{type = ti.id, name = sname, capture_idx = -1, capture_node = -1, forbid_extra = forbids_extra(b.reg, ti.id)}) { return -1 }
	fields_list, ferr := make([dynamic]Field_Info, 0, int(v.field_count), b.scratch); if ferr != nil { b.err = ferr; return sidx }
	collect_struct_fields(b, ti, ti, v, 0, &fields_list, sidx); if b.err != nil { return sidx }
	if len(fields_list) > int(max(u16)) + 1 { b.err = Model_Error{kind = .Unsupported, want = {ti.id, "members"}}; return sidx }

	fields, fcerr := slice.clone(fields_list[:], b.arena); if fcerr != nil { b.err = fcerr; return sidx }
	names, nerr := make([]string, len(fields), b.arena); if nerr != nil { b.err = nerr; return sidx }
	for f, fi in fields { names[fi] = f.name }
	slots: []u32
	if len(fields) > 0 {
		cap_slots := 8; for cap_slots < 2 * len(fields) { cap_slots <<= 1 }
		slots_buf, serr := make([]u32, cap_slots, b.arena); if serr != nil { b.err = serr; return sidx }
		mask := u32(cap_slots - 1)
		for f, fi in fields {
			h := tape.text_hash(transmute([]u8)f.name) & mask
			for slots_buf[h] != 0 {
				if names[slots_buf[h] - 1] == f.name { b.err = Model_Error{kind = .Bad_Tag, pointer = f.odin_name, want = {ti.id, f.name}}; return sidx }
				h = (h + 1) & mask
			}
			slots_buf[h] = u32(fi + 1)
		}
		slots = slots_buf
	}
	svals := make([dynamic]Validator, b.scratch)
	if b.reg != nil { for x in b.reg.validators { if x.type == ti.id && len(x.field) == 0 && !b_push(b, &svals, x.v) { return sidx } } }
	validators, verr := slice.clone(svals[:], b.arena); if verr != nil { b.err = verr; return sidx }
	b.structs[sidx].fields, b.structs[sidx].names, b.structs[sidx].slots, b.structs[sidx].validators = fields, names, slots, validators
	return sidx
}

@(private)
collect_struct_fields :: proc(b: ^Plan_Builder, owner_ti, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Struct, base_offset: uintptr, fields_list: ^[dynamic]Field_Info, sidx: i32) {
	bad_tag :: proc(b: ^Plan_Builder, owner: typeid, ptr, item: string) { b.err = Model_Error{kind = .Bad_Tag, pointer = ptr, want = {owner, item}} }
	for i in 0 ..< int(v.field_count) {
		fname := v.names[i]; if fname == "_" { continue }
		fti, ftag, foff := v.types[i], v.tags[i], base_offset + v.offsets[i]
		fmt_tag, terr := parse_format_tag(ftag, b.tag, b.arena)
		if terr != nil { b.err = terr; return }
		if fmt_tag.refused != "" { bad_tag(b, owner_ti.id, fname, fmt_tag.refused); return }
		if fmt_tag.skip { continue }

		if typed.struct_field_is_using(v, i) {
			if emb, is_emb := runtime.type_info_base(fti).variant.(^runtime.Type_Info_Struct); is_emb && typed.is_plain_struct(emb) && builtin_carrier_kind(fti) == .Invalid {
				collect_struct_fields(b, owner_ti, fti, emb, foff, fields_list, sidx); if b.err != nil { return }; continue
			}
		}
		if fti.id == Fields_Set {
			if b.structs[sidx].has_fields_set { bad_tag(b, owner_ti.id, fname, "Fields_Set"); return }
			b.structs[sidx].has_fields_set, b.structs[sidx].fields_set_offset = true, foff; continue
		}
		if fmt_tag.unknown {
			m_info, is_map := runtime.type_info_base(fti).variant.(^runtime.Type_Info_Map)
			if b.structs[sidx].forbid_extra || b.structs[sidx].capture_idx >= 0 || !is_map || runtime.type_info_base(m_info.key).id != string { bad_tag(b, owner_ti.id, fname, "unknown"); return }
			cnode := compile_type_node(b, fti); if b.err != nil { return }
			b.structs[sidx].capture_idx, b.structs[sidx].capture_offset, b.structs[sidx].capture_node = i32(i), foff, cnode; continue
		}

		wire_name := fname
		if fmt_tag.has_name { cerr: runtime.Allocator_Error; wire_name, cerr = strings.clone(fmt_tag.name, b.arena); if cerr != nil { b.err = cerr; return } } else if b.reg != nil && b.reg.naming.fields != .None { rerr: runtime.Allocator_Error; wire_name, rerr = rename_text(fname, b.reg.naming.fields, b.arena); if rerr != nil { b.err = rerr; return } }

		fnode := compile_type_node(b, fti); if b.err != nil { return }
		mr: Member_Rule; subject := subject_of(fti, b.reg)
		if !collect_type_rules(b, fti, &mr) { bad_tag(b, owner_ti.id, fname, mr.refused); return }
		clear(&mr.validators) // Type-level named validators live on Type_Node.
		if b.reg != nil { for x in b.reg.fields { if (x.type == owner_ti.id || x.type == ti.id) && x.field == fname && !read_tag(x.tag, subject, true, &mr, b.scratch) { bad_tag(b, owner_ti.id, fname, mr.refused); return } } }
		if model_tag, has_mtag := typed.tag_lookup(ftag, "model"); has_mtag && !read_tag(model_tag, subject, true, &mr, b.scratch, swallows = true) { bad_tag(b, owner_ti.id, fname, mr.refused); return }
		if fmt_tag.required && mr.access == .Read_Only { bad_tag(b, owner_ti.id, fname, "required"); return }

		has_def := false; def: Default_Of
		for d in b.defaults { if (d.type == owner_ti.id || d.type == ti.id) && d.field == fname { has_def, def = true, d } }
		bf, has_bf := before_of(b.reg, owner_ti.id, fname); if !has_bf && ti.id != owner_ti.id { bf, has_bf = before_of(b.reg, ti.id, fname) }

		afters_dyn := make([dynamic]Validator, b.scratch)
		if b.reg != nil { for x in b.reg.validators { if (x.type == owner_ti.id || x.type == ti.id) && x.field == fname && !b_push(b, &afters_dyn, x.v) { return } } }
		ridx := compile_rule_leaf(b, mr.rules, fti); if b.err != nil { return }
		named_vals := compile_named_validators(b, mr.validators[:], owner_ti.id, fname); if b.err != nil { return }

		afters: []Validator
		if len(afters_dyn) > 0 { aerr: runtime.Allocator_Error; afters, aerr = slice.clone(afters_dyn[:], b.arena); if aerr != nil { b.err = aerr; return } }
		if foff > uintptr(max(u32)) { b.err = Model_Error{kind = .Unsupported, pointer = fname, want = {owner_ti.id, "member offset"}}; return }
		is_optional := (mr.optional || has_def) && !fmt_tag.required
		flags: Stream_Field_Flags
		if mr.access == .Read_Only    { flags += {.Read_Only} }
		if mr.access == .Write_Only   { flags += {.Write_Only} }
		if is_optional                { flags += {.Optional} }
		if (fmt_tag.required || !is_optional) && mr.access != .Read_Only { flags += {.Required} }
		if mr.not_null                { flags += {.Not_Null} }
		if fmt_tag.omit_empty         { flags += {.Omit_Empty} }
		if fmt_tag.omit_unset         { flags += {.Omit_Unset} }
		if mr.rules.unique            { flags += {.Has_Unique} }
		if has_bf                     { flags += {.Has_Before} }
		if len(afters_dyn) > 0 || len(named_vals) > 0 { flags += {.Has_After} }
		if mr.secret || fmt_tag.secret { flags += {.Secret} }
		if has_def { flags += {.Has_Default}; if !default_is_zero(def) { flags += {.Nonzero_Default} } }
		if !b_push(b, fields_list, Field_Info{fname, wire_name, foff, fnode, ridx, flags, def.make, def.data, bf, afters, named_vals}) { return }
	}
}

@(private)
struct_find_field :: proc "contextless" (s: ^Struct_Info, name: string) -> int {
	if len(s.slots) == 0 { return -1 }
	mask := u32(len(s.slots) - 1)
	for h := tape.text_hash(transmute([]u8)name) & mask; ; h = (h + 1) & mask {
		k := s.slots[h]; if k == 0 { return -1 }
		if s.names[k - 1] == name { return int(k - 1) }
	}
}

@(private)
find_struct_info :: proc "contextless" (plan: ^Type_Plan, S: typeid) -> ^Struct_Info {
	for &s in plan.structs { if s.type == S { return &s } }; return nil
}

// Whether `name` is a clean printable ASCII wire key (1..=252 bytes) safe to copy verbatim
// into format-agnostic wire key emitters (CBOR, MessagePack).
@(private = "file")
clean_wire_key :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || len(name) > 252 { return false }
	for c in transmute([]u8)name {
		if c < 0x20 || c >= 0x7f { return false }
	}
	return true
}

@(private = "file", rodata)
EMPTY_ENCODED_KEYS := [16]u8{}

// Lazily populates `p.encoded_keys_ptr` and `si.encoded_fields` into `p.arena` on first use by a format
// providing `encode` (e.g. JSON `"name":`), thread-safely under `p.encoded_keys_mu`.
@(private, cold)
build_encoded_keys :: #force_no_inline proc(p: ^Type_Plan, encode: Key_Encoder) -> [^]u8 {
	sync.mutex_guard(&p.encoded_keys_mu)
	if ptr := intrinsics.atomic_load_explicit(&p.encoded_keys_ptr, .Acquire); ptr != nil {
		return ptr
	}
	if p.encoded_keys_bad || encode == nil || !p.arena_ready {
		p.encoded_keys_bad = true
		return nil
	}
	arena := mem.dynamic_arena_allocator(&p.arena)
	total_fields := 0
	for &si in p.structs { total_fields += len(si.dump_fields) }
	est := len(p.wire_keys) + total_fields * 4 + 16
	ekeys, eerr := make([dynamic]u8, 0, est, arena)
	ok := eerr == nil
	if ok {
		for &si in p.structs {
			efs, ferr := make([]Dump_Field, len(si.dump_fields), arena)
			if ferr != nil { ok = false; break }
			copy(efs, si.dump_fields)
			for &df in efs {
				if df.kind == .Invalid { break }
				df.key_off, df.key_size = 0, 0
				if len(ekeys) > int(max(u16)) { continue }
				off := len(ekeys)
				sz, kerr := encode(&ekeys, si.fields[df.field_idx].name)
				if kerr != nil { ok = false; break }
				if sz > 0 {
					df.key_off, df.key_size = u16(off), sz
				} else {
					resize(&ekeys, off)
				}
			}
			if !ok { break }
			si.encoded_fields = efs
		}
	}
	if ok && len(ekeys) > 0 {
		pad: [16]u8
		if _, perr := append(&ekeys, ..pad[:]); perr != nil { ok = false }
	}
	if !ok {
		for &si in p.structs { si.encoded_fields = nil }
		p.encoded_keys_bad = true
		return nil
	}
	ptr := raw_data(ekeys) if len(ekeys) > 0 else raw_data(EMPTY_ENCODED_KEYS[:])
	intrinsics.atomic_store_explicit(&p.encoded_keys_ptr, ptr, .Release)
	return ptr
}

@(private)
finalize_stream_plan :: proc(p: ^Type_Plan, arena, scratch: runtime.Allocator) -> runtime.Allocator_Error {
	p.can_stream = true
	elem_buf := make([dynamic]Stream_Field, 0, 16, scratch) or_return
	wkeys := make([dynamic]u8, 0, 256, scratch) or_return

	for &tn in p.nodes {
		if tn.kind == .Union || tn.kind == .Value || tn.kind == .Custom || tn.kind == .Bit_Set || tn.kind == .Raw || tn.has_unique { p.can_stream = false }
		if len(tn.named_validators) > 0 { p.has_named_validators, p.has_validators, p.can_stream = true, true, false }
		if tn.child >= 0 {
			ctn := &p.nodes[tn.child]; tn.elem_field_idx = i32(len(elem_buf))
			append(&elem_buf, Stream_Field{expected = {word = NO_KEY}, node = tn.child, rule_idx = ctn.rule_idx, struct_idx = ctn.struct_idx, flags = {.Is_Elem}, kind = ctn.kind}) or_return
		}
	}

	for &si in p.structs {
		if si.capture_idx >= 0 { p.can_stream = false; p.has_capture = true }
		if len(si.validators) > 0 { p.has_validators = true }
		sfs := make([]Stream_Field, len(si.fields) + 1, arena) or_return
		dump_count := 0
		for &f in si.fields {
			if .Write_Only not_in f.flags { dump_count += 1 }
		}
		dfs := make([]Dump_Field, dump_count + 1, arena) or_return
		di := 0
		for &f, fi in si.fields {
			ftn := &p.nodes[f.node]
			if (.Has_Before in f.flags) || (.Has_Unique in f.flags) { p.can_stream = false }
			if .Has_After in f.flags { p.has_validators = true }
			if len(f.named_validators) > 0 { p.has_named_validators = true }
			if .Secret in f.flags { p.has_secrets = true }

			sf := Stream_Field{expected = {word = NO_KEY}, node = f.node, rule_idx = f.rule_idx if f.rule_idx > 0 else ftn.rule_idx, offset = u32(f.offset), struct_idx = ftn.struct_idx, field_idx = u16(fi), flags = f.flags, kind = ftn.kind}
			if .Nonzero_Default in f.flags { if fi < 64 { si.def_mask0 |= u64(1) << uint(fi) } else { si.has_def_hi = true } }
			if .Required in f.flags { if fi < 64 { si.req_mask0 |= u64(1) << uint(fi) } else { si.has_req_hi = true } }
			if .Read_Only not_in f.flags { sf.expected = hook.expected_key(f.name) }
			if .Has_After not_in f.flags && leaf_node(p, f.node) != nil { sf.flags += {.Plain_Leaf} }
			sfs[fi] = sf

			if .Write_Only not_in f.flags {
				dflags: Dump_Field_Flags
				if .Omit_Empty in f.flags { dflags += {.Omit_Empty}; si.has_dump_omit, p.has_dump_omit = true, true }
				if .Omit_Unset in f.flags { dflags += {.Omit_Unset}; si.has_dump_omit, p.has_dump_omit = true, true }
				if .Optional in f.flags   { dflags += {.Optional};   si.has_optional, p.has_optional = true, true }
				if .Secret in f.flags     { dflags += {.Secret};     si.has_secret = true }
				if .Read_Only in f.flags  { dflags += {.Read_Only} }

				koff, ksize := u16(0), u8(0)
				if clean_wire_key(f.name) && len(wkeys) <= int(max(u16)) {
					off := len(wkeys)
					non_zero_resize(&wkeys, off + len(f.name)) or_return
					copy(wkeys[off:], f.name)
					koff, ksize = u16(off), u8(len(f.name))
				}
				dfs[di] = Dump_Field{
					offset    = u32(f.offset),
					node      = f.node,
					field_idx = u16(fi),
					key_off   = koff,
					kind      = ftn.kind,
					key_size  = ksize,
					flags     = dflags,
				}
				di += 1
			}
		}
		sfs[len(si.fields)] = {expected = {word = NO_KEY}, node = -1, struct_idx = -1, kind = .Invalid}
		si.stream_fields = sfs
		dfs[di] = {node = -1, kind = .Invalid}
		si.dump_fields = dfs
	}

	if len(wkeys) > 0 {
		pad: [16]u8
		append(&wkeys, ..pad[:]) or_return
		p.wire_keys = slice.clone(wkeys[:], arena) or_return
	}
	if len(elem_buf) > 0 { append(&elem_buf, Stream_Field{expected = {word = NO_KEY}, node = -1, struct_idx = -1, kind = .Invalid}) or_return }
	p.elem_fields = slice.clone(elem_buf[:], arena) or_return
	rtn := &p.nodes[p.root]
	p.root_field = {expected = {word = NO_KEY}, node = p.root, rule_idx = rtn.rule_idx, struct_idx = rtn.struct_idx, flags = {.Is_Root}, kind = rtn.kind}
	return nil
}
