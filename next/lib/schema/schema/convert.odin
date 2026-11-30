// Draft conversion: a Draft 4, 6, 7, 2019-09 or 2020-12 schema as a Draft 2020-12 schema document.
package schema

import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// The converted document is written with `allocator`, which also holds the read until the write is done.
@(require_results)
convert_to_2020_12 :: proc(doc: ^tape.Document, opts := Options{}, allocator := context.allocator) -> (tape.Document, Error) {
	res := Resolver{opts = opts}
	defer resolver_destroy(&res)
	d, rerr := read(doc, tape.ROOT, &res, allocator)
	if rerr.kind != .None { return {}, rerr }
	defer rules.description_destroy(&d)
	return write_schema(&d, allocator)
}
