// Before-load value coercions operating natively on `rules.Value` (zero serialize-reparse).
package model

import "base:runtime"
import "stury:lib/schema/rules"

// Rewrites a member's value before it is read. It gets a copy of the parsed value, returns the value to read instead, and
// refuses the member by failing `r`.
Before_Fn :: proc(value: rules.Value, r: ^Report) -> rules.Value

@(private)
Before_Of :: struct { type: typeid, field: string, fn: Before_Fn }

// Registers `rewrite` for member `field` of `T`, replacing any earlier one. A nil `rewrite` is refused.
register_before :: proc(reg: ^Registry, $T: typeid, field: string, rewrite: Before_Fn) -> runtime.Allocator_Error {
	if rewrite == nil { return .Invalid_Argument }
	return add_hook(reg, &reg.befores, Before_Of{T, field, rewrite}, true)
}

@(private)
before_of :: proc(reg: ^Registry, owner: typeid, field: string) -> (fn: Before_Fn, ok: bool) {
	if reg != nil { for x in reg.befores { if x.type == owner && x.field == field { return x.fn, true } } }
	return
}
