package sheet

import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Format-surface helpers: `error_message`, `Plan`, `Unmarshal_Options`, and `plan_make`.

error_message :: proc "contextless" (buf: []u8, err: tape.Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.Xlsx))
}

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options

// Precompiles a typed plan for `T` reusing it across `unmarshal` and `marshal` calls.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	return typed.plan_make(T, TAG, opts, allocator)
}
