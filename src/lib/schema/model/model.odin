// Typed Odin data models: reflection, validation rules, defaults, carriers, coercions, and schema generation.
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

// Tracks which members of a struct were explicitly present in a load or patch (inline 128-bit + wide fallback).
Fields_Set :: struct { bits: [2]u64, wide: []u64 }

@(private)
fields_set_has :: proc "contextless" (s: Fields_Set, idx: int) -> bool {
	if idx < 0 { return false }
	if idx < 128 { return (s.bits[idx / 64] >> uint(idx % 64)) & 1 != 0 }
	w := (idx - 128) / 64
	return w < len(s.wide) && (s.wide[w] >> uint((idx - 128) % 64)) & 1 != 0
}

@(private)
fields_set_set :: proc(s: ^Fields_Set, idx, total_fields: int, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if idx < 0 { return nil }
	if idx < 128 { s.bits[idx / 64] |= u64(1) << uint(idx % 64); return nil }
	w := (idx - 128) / 64
	if w >= len(s.wide) {
		fresh := make([]u64, max(w + 1, (total_fields - 128 + 63) / 64), allocator) or_return
		if len(s.wide) > 0 { copy(fresh, s.wide); delete(s.wide, allocator) }
		s.wide = fresh
	}
	s.wide[w] |= u64(1) << uint((idx - 128) % 64)
	return nil
}

@(private)
fields_set_copy :: proc(dst: ^Fields_Set, src: Fields_Set, allocator: runtime.Allocator) -> (wrote_alloc: bool, err: runtime.Allocator_Error) {
	dst.bits = src.bits
	if len(src.wide) == 0 { dst.wide = nil; return false, nil }
	wcopy := make([]u64, len(src.wide), allocator) or_return
	copy(wcopy, src.wide)
	dst.wide = wcopy
	return true, nil
}

@(private)
fields_set_destroy :: proc(s: ^Fields_Set, allocator := context.allocator) { if s != nil { delete(s.wide, allocator); s^ = {} } }

Naming :: struct { fields: typed.Rename, enum_members: typed.Rename, union_tag: string }
Type_Rule :: struct { type: typeid, tag: string }
Field_Rule_Of :: struct { type: typeid, field, tag: string }
Extra :: enum u8 { Ignore, Forbid }

// Rewrites a member's value before it is read. It gets a copy of the parsed value, returns the value to read instead, and
// refuses the member by failing `r`.
Before_Fn :: proc(value: rules.Value, r: ^Report) -> rules.Value

@(private)
Before_Of :: struct { type: typeid, field: string, fn: Before_Fn }

@(private)
Loads :: struct { defaults: [dynamic]Default_Of, forbids: [dynamic]typeid, memory: mem.Dynamic_Arena, arena_ready: bool }

Registry :: struct {
	naming: Naming, types: [dynamic]Type_Rule, fields: [dynamic]Field_Rule_Of, loads: Loads,
	validators: [dynamic]Validator_Of, befores: [dynamic]Before_Of, customs: [dynamic]Custom_Of,
	enums: [dynamic]Enum_Rule, unions: [dynamic]Union_Rule, schemas: [dynamic]Schema_Of,
}

@(private)
reg_arena :: proc(reg: ^Registry) -> runtime.Allocator {
	if !reg.loads.arena_ready {
		reg.loads.arena_ready = true
		mem.dynamic_arena_init(&reg.loads.memory, context.allocator, context.allocator)
	}
	return mem.dynamic_arena_allocator(&reg.loads.memory)
}

@(private)
kept :: proc(reg: ^Registry, text: string) -> (string, runtime.Allocator_Error) {
	if len(text) == 0 { return "", nil }
	return strings.clone(text, reg_arena(reg))
}

register :: proc {
	register_naming, register_type, register_field, register_default, register_factory,
	register_extra, register_after, register_validator, register_before, register_custom,
	register_enum, register_union, register_schema,
}

@(private)
register_naming :: proc(reg: ^Registry, naming: Naming) -> runtime.Allocator_Error { ut := kept(reg, naming.union_tag) or_return; reg.naming = naming; reg.naming.union_tag = ut; return nil }
register_type :: proc(reg: ^Registry, rule: Type_Rule) -> runtime.Allocator_Error { _, err := append(&reg.types, Type_Rule{rule.type, kept(reg, rule.tag) or_return}); return err }
register_field :: proc(reg: ^Registry, rule: Field_Rule_Of) -> runtime.Allocator_Error { _, err := append(&reg.fields, Field_Rule_Of{rule.type, kept(reg, rule.field) or_return, kept(reg, rule.tag) or_return}); return err }

register_default :: proc(reg: ^Registry, $T: typeid, field: string, value: $V) -> Error where !intrinsics.type_is_proc(V) {
	held: rawptr
	path: Kind_Path
	if ft := find_member_type(type_info_of(T), field, &path); ft != nil { val := value; held = default_constant(reg, ft, field, any{&val, typeid_of(V)}) or_return }
	if aerr := add_default(reg, {T, field, copied_constant, held, true}); aerr != nil { return aerr }
	return nil
}

register_factory :: proc(reg: ^Registry, $T: typeid, field: string, make_fn: proc(allocator: runtime.Allocator) -> $V) -> runtime.Allocator_Error {
	if has_member(T, field, nil) && !has_member(T, field, V) { return .Invalid_Argument }
	made :: proc(dest, data: rawptr, allocator: runtime.Allocator) -> runtime.Allocator_Error { (^V)(dest)^ = (proc(allocator: runtime.Allocator) -> V)(data)(allocator); return nil }
	return add_default(reg, {T, field, made, rawptr(make_fn), false})
}

register_extra :: proc(reg: ^Registry, $T: typeid, extra: Extra) -> runtime.Allocator_Error {
	for x, i in reg.loads.forbids { if x == T { unordered_remove(&reg.loads.forbids, i); break } }
	if extra == .Forbid { _, err := append(&reg.loads.forbids, T); return err }
	return nil
}

@(private)
find_member_type :: proc(ti: ^runtime.Type_Info, field: string, path: ^Kind_Path) -> ^runtime.Type_Info {
	if ti == nil || len(field) == 0 || path.len == len(path.ids) { return nil }
	for id in path.ids[:path.len] { if id == ti.id { return nil } }
	path.ids[path.len] = ti.id; path.len += 1
	defer path.len -= 1
	st, ok := runtime.type_info_base(ti).variant.(^runtime.Type_Info_Struct); if !ok { return nil }
	for i in 0 ..< int(st.field_count) {
		if st.names[i] == field { return st.types[i] }
		if typed.struct_field_is_using(st, i) && builtin_carrier_kind(st.types[i]) == .Invalid {
			if emb, is_emb := runtime.type_info_base(st.types[i]).variant.(^runtime.Type_Info_Struct); is_emb && typed.is_plain_struct(emb) {
				if hit := find_member_type(st.types[i], field, path); hit != nil { return hit }
			}
		}
	}
	return nil
}

@(private)
has_member :: proc(T: typeid, field: string, V: typeid) -> bool {
	path: Kind_Path
	ft := find_member_type(type_info_of(T), field, &path)
	return ft != nil && (V == nil || ft.id == V)
}
@(private)
add_default :: proc(reg: ^Registry, d: Default_Of) -> runtime.Allocator_Error { entry := d; entry.field = kept(reg, d.field) or_return; _, err := append(&reg.loads.defaults, entry); return err }
@(private)
add_hook :: proc(reg: ^Registry, list: ^[dynamic]$X, x: X, replace: bool) -> runtime.Allocator_Error {
	if replace { for &y in list { if y.type == x.type && y.field == x.field { f := y.field; y = x; y.field = f; return nil } } }
	entry := x; entry.field = kept(reg, x.field) or_return; _, err := append(list, entry); return err
}

// Options for `compile`.
Compile_Options :: struct {
	// The struct tag key a format reads wire names under, the shared `"stury"` key when empty. A member with no tag under it
	// is read under `"stury"`.
	tag: string,
}

Model :: struct($T: typeid) { plan: Type_Plan, judging: ^Applied, constants: mem.Dynamic_Arena, const_ready: bool }

// Type-erased view of a compiled `Model(T)` so format streaming/dumping entrypoints instantiate once per format mode
// instead of once per `$T`.
Model_View :: struct {
	plan:    ^Type_Plan,
	judging: ^Applied,
	ti:      ^runtime.Type_Info,
}

model_view :: #force_inline proc "contextless" (m: ^Model($T)) -> Model_View {
	if m == nil { return {} }
	return {plan = &m.plan, judging = m.judging, ti = type_info_of(T)}
}

// Callers must free a returned `Model_Error` with `error_destroy(err, allocator)`.
// `allocator` must be thread-safe if the compiled `Model(T)` is shared across threads for JSON dumping.
@(require_results)
compile :: proc(reg: ^Registry, $T: typeid, opts := Compile_Options{}, allocator := context.allocator) -> (m: Model(T), err: Error) {
	tag := opts.tag if opts.tag != "" else typed.SHARED_TAG
	m.const_ready = true
	mem.dynamic_arena_init(&m.constants, allocator, allocator)
	defer if err != nil { model_destroy(&m) }
	if reg != nil {
		if uerr := unknown_member(reg); uerr != nil { model_destroy(&m); return {}, own_model_error(uerr, allocator) }
		if eerr := enum_rules_refused(reg); eerr.kind != .None { model_destroy(&m); return {}, own_model_error(eerr, allocator) }
	}
	scratch_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch_arena, allocator, allocator); defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)
	defaults := copied_defaults(reg, mem.dynamic_arena_allocator(&m.constants), scratch) or_return
	m.plan = build_type_plan(reg, T, tag, defaults, allocator, scratch) or_return
	j, jerr := judging_of(reg, &m.plan, allocator, scratch)
	if jerr != nil { model_destroy(&m); return {}, own_model_error(jerr, allocator) }
	m.judging = j
	if m.judging != nil { m.plan.can_stream = false }
	return m, nil
}

@(private)
unknown_member :: proc(reg: ^Registry) -> Error {
	refused :: proc(type: typeid, field, item: string) -> Error { return Model_Error{kind = .Bad_Tag, pointer = field, want = {type, item}} }
	for x in reg.fields { if !has_member(x.type, x.field, nil) { return refused(x.type, x.field, x.tag) } }
	for x in reg.loads.defaults { if !has_member(x.type, x.field, nil) { return refused(x.type, x.field, "default") } }
	for x in reg.befores { if !has_member(x.type, x.field, nil) { return refused(x.type, x.field, "before") } }
	for x in reg.validators { if len(x.field) > 0 && !has_member(x.type, x.field, nil) { return refused(x.type, x.field, "after") } }
	return nil
}

destroy :: proc { registry_destroy, model_destroy, sink_destroy, fields_set_destroy, error_destroy, partial_destroy }

@(private)
own_model_error :: proc(err: Error, allocator: runtime.Allocator) -> Error {
	me, ok := err.(Model_Error)
	if !ok || me.owned || (len(me.pointer) == 0 && len(me.operand) == 0 && len(me.want.text) == 0) { return err }
	ptr, op, wt: string
	aerr: runtime.Allocator_Error
	if len(me.pointer) > 0   { ptr, aerr = strings.clone(me.pointer, allocator) }
	if aerr == nil && len(me.operand) > 0   { op, aerr = strings.clone(me.operand, allocator) }
	if aerr == nil && len(me.want.text) > 0 { wt, aerr = strings.clone(me.want.text, allocator) }
	if aerr != nil { delete(ptr, allocator); delete(op, allocator); delete(wt, allocator); return aerr }
	me.pointer, me.operand, me.want.text, me.owned = ptr, op, wt, true
	return me
}

@(private)
registry_destroy :: proc(reg: ^Registry) {
	if reg == nil { return }
	delete(reg.validators); delete(reg.befores); delete(reg.types); delete(reg.fields)
	delete(reg.loads.defaults); delete(reg.loads.forbids); delete(reg.customs)
	delete(reg.enums); delete(reg.unions); delete(reg.schemas)
	if reg.loads.arena_ready { mem.dynamic_arena_destroy(&reg.loads.memory) }
	reg^ = {}
}

@(private)
model_destroy :: proc(m: ^Model($T)) {
	if m == nil { return }
	judging_destroy(m.judging); type_plan_destroy(&m.plan)
	if m.const_ready { mem.dynamic_arena_destroy(&m.constants) }
	m^ = {}
}

// The types `kinds_along` / `held_next` / `find_member_type` are inside of, ending recursive walks.
@(private)
Kind_Path :: struct { ids: [16]typeid, len: int }

@(private)
held_type :: proc(ti: ^runtime.Type_Info) -> ^runtime.Type_Info {
	if ti == nil { return nil }
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Pointer: return v.elem
	case ^runtime.Type_Info_Union:   if len(v.variants) == 1 && !v.no_nil { return v.variants[0] }
	}
	return nil
}

// The type `cur` holds, nil where the chain of held types in `path` would meet a type again.
@(private)
held_next :: proc(cur: ^runtime.Type_Info, path: ^Kind_Path) -> ^runtime.Type_Info {
	next := held_type(cur)
	if next == nil || path.len == len(path.ids) { return nil }
	path.ids[path.len] = cur.id; path.len += 1
	for id in path.ids[:path.len] { if id == next.id { return nil } }
	return next
}

// The type `ti` holds past every pointer and one-armed union.
@(private)
held_base :: proc(ti: ^runtime.Type_Info) -> ^runtime.Type_Info {
	path: Kind_Path
	base := ti
	for next := held_next(base, &path); next != nil; next = held_next(base, &path) { base = next }
	return base
}

// Registers `rewrite` for member `field` of `T`, replacing any earlier one. A nil `rewrite` is refused.
@(private)
register_before :: proc(reg: ^Registry, $T: typeid, field: string, rewrite: Before_Fn) -> runtime.Allocator_Error {
	if rewrite == nil { return .Invalid_Argument }
	return add_hook(reg, &reg.befores, Before_Of{T, field, rewrite}, true)
}

@(private)
before_of :: proc(reg: ^Registry, owner: typeid, field: string) -> (fn: Before_Fn, ok: bool) {
	if reg != nil { for x in reg.befores { if x.type == owner && x.field == field { return x.fn, true } } }
	return
}

@(private)
forbids_extra :: proc(reg: ^Registry, owner: typeid) -> bool {
	if reg != nil { for x in reg.loads.forbids { if x == owner { return true } } }
	return false
}