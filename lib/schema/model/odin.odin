// Thin compatibility re-exports for Odin source codegen (`stury:lib/schema/gen`).
package model

import "base:runtime"
import "stury:lib/schema/gen"
import "stury:lib/schema/rules"

Fragment_Token :: gen.Fragment_Token

// Delegates to `gen.write_odin`, converting `gen.Gen_Error` into `Model_Error` with zero extra allocations.
@(require_results)
write_odin :: proc(d: ^rules.Description, package_name: string, format_assert := false, allocator := context.allocator) -> (string, Error) {
	src, err := gen.write_odin(d, package_name, format_assert, allocator)
	if err == nil {
		return src, nil
	}
	switch e in err {
	case gen.Gen_Error:
		kind: Error_Kind = .Bad_Option if e.kind == .Bad_Option else .Unsupported if e.kind == .Unsupported else .None
		return src, Model_Error{kind = kind, pointer = e.pointer, operand = e.operand, want = {text = e.message}, owned = e.owned}
	case runtime.Allocator_Error:
		return src, e
	}
	return src, nil
}
