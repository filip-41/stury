// Enum spelling rules, union dispatch rules, and identifier renaming.
package model

import "base:runtime"
import "core:reflect"
import "core:slice"
import "core:strings"
import "stury:lib/ops/typed"

// How a model spells enum values: by member name or by underlying integer.
Enum_Spelling :: typed.Enum_Spelling
// How a struct or enum member with no explicit alias is renamed from its Odin identifier.
Rename :: typed.Rename
// How a model spells the members of enum `type`.
Enum_Rule :: struct { type: typeid, by_number: bool, renames: []Enum_Rename }
Enum_Rename :: struct { member, name: string }

// Registers how `rule.type`'s members are spelled, replacing any earlier rule for `rule.type`.
register_enum :: proc(reg: ^Registry, rule: Enum_Rule) -> runtime.Allocator_Error {
	for &x in reg.enums {
		if x.type != rule.type { continue }
		if slice.equal(x.renames, rule.renames) { x.by_number = rule.by_number; return nil }
		x = own_enum_rule(reg, rule) or_return
		return nil
	}
	_, err := append(&reg.enums, own_enum_rule(reg, rule) or_return); return err
}

@(private)
own_enum_rule :: proc(reg: ^Registry, rule: Enum_Rule) -> (owned: Enum_Rule, err: runtime.Allocator_Error) {
	owned = Enum_Rule{type = rule.type, by_number = rule.by_number, renames = slice.clone(rule.renames, reg_arena(reg)) or_return}
	for &x in owned.renames { x = {kept(reg, x.member) or_return, kept(reg, x.name) or_return} }
	return
}

// Computes the spelled names for enum `type` into `names` (initialized with its Odin names, one per member in order),
// allocating the renamed strings in `allocator`, which must free in bulk: the strings it replaces are not freed.
// Returns `by_name == false` for integer spelling.
@(private)
enum_names :: proc(reg: ^Registry, type: typeid, names: []string, allocator: runtime.Allocator) -> (by_name: bool, err: runtime.Allocator_Error) {
	by_name = reg.naming.enums == .Name
	rule: Maybe(Enum_Rule)
	for x in reg.enums { if x.type == type { rule, by_name = x, !x.by_number } }
	if !by_name { return false, nil }
	if reg.naming.enum_members != .None {
		for &name in names {
			lowered := rename_text(name, .Snake, allocator) or_return
			name = rename_text(lowered, reg.naming.enum_members, allocator) or_return
		}
	}
	if r, ruled := rule.?; ruled {
		own := reflect.enum_field_names(type)
		assert(len(names) == len(own))
		for x in r.renames { for member, i in own { if member == x.member { names[i] = strings.clone(x.name, allocator) or_return } } }
	}
	return true, nil
}

// Checks every registered enum rule for member names the enum lacks.
@(private)
enum_rules_refused :: proc(reg: ^Registry) -> Model_Error {
	if reg == nil { return {} }
	for x in reg.enums {
		own := reflect.enum_field_names(x.type)
		for r in x.renames { if !slice.contains(own, r.member) { return {kind = .Bad_Tag, want = {x.type, r.member}} } }
	}
	return {}
}

// How a model dispatches a union value: by a tag member naming the arm, by the first arm that reads, or by the one arm
// that reads (two matching is refused). `Union_Rule.tag` names the tag member and only `.Tag` reads it.
Union_Mode :: enum u8 { Tag, First_Match, One_Match }
Union_Rule :: struct { type: typeid, mode: Union_Mode, tag: string }

// Registers how union `rule.type` is read and described, replacing any earlier rule for `rule.type`.
register_union :: proc(reg: ^Registry, rule: Union_Rule) -> runtime.Allocator_Error {
	for &x in reg.unions {
		if x.type != rule.type { continue }
		tag := x.tag if x.tag == rule.tag else kept(reg, rule.tag) or_return
		x = {rule.type, rule.mode, tag}
		return nil
	}
	_, err := append(&reg.unions, Union_Rule{rule.type, rule.mode, kept(reg, rule.tag) or_return}); return err
}

@(private)
union_rule_of :: proc(reg: ^Registry, type: typeid) -> (mode: Union_Mode, tag: string) {
	mode = .Tag; if reg == nil { return }; tag = reg.naming.union_tag
	for x in reg.unions {
		if x.type != type { continue }
		mode = x.mode
		if x.mode != .Tag { tag = "" } else if x.tag != "" { tag = x.tag }
		break
	}
	return
}

// Spells `name` according to `style`, allocating with `allocator`. A style of `.None` still clones, so the result is
// always owned by `allocator`.
@(private)
rename_text :: proc(name: string, style: Rename, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if style == .None || len(name) == 0 { return strings.clone(name, allocator) }
	buf, err := make([dynamic]u8, 0, len(name) + 8, allocator)
	if err != nil { return "", err }
	if rerr := typed.rename_member(&buf, name, style); rerr != nil {
		delete(buf)
		return "", rerr
	}
	return string(buf[:]), nil
}