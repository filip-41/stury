package xsd

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

Error_Kind :: enum u8 {
	None,
	Syntax,
	No_Schema,
	Unsupported,
	Unresolved_Ref,
	Cycle,
	Duplicate_Name,
	Bad_Facet,
	Bad_Check,
	Budget_Exceeded,
	No_Memory,
}

// Structured error with byte offset and 1-based `(line, col)` when available (0 when locationless).
// `message` is static; `name` is owned when `owned` is true and freed by `error_destroy`.
Error :: struct {
	message:   string,
	name:      string,
	allocator: runtime.Allocator,
	offset:    u64,
	line:      u32,
	col:       u32,
	kind:      Error_Kind,
	owned:     bool,
}

@(optimization_mode = "favor_size")
error_destroy :: proc(e: ^Error) {
	if e == nil {
		return
	}
	if e.owned {
		delete(e.name, e.allocator)
	}
	e^ = {}
}

@(private, optimization_mode = "favor_size")
make_error :: proc(
	kind: Error_Kind,
	message: string,
	allocator: runtime.Allocator,
	src: []u8 = nil,
	offset: u64 = 0,
	name := "",
) -> Error {
	out := Error{kind = kind, message = message}
	if src != nil {
		clamped := min(offset, u64(len(src)))
		place := tape.offset_place(src, nil, clamped)
		out.offset = clamped
		if place.ok {
			out.line = u32(min(place.line, u64(max(u32))))
			out.col = u32(min(place.col, u64(max(u32))))
		}
	}
	if name == "" {
		return out
	}
	cp, err := strings.clone(name, allocator)
	if err != nil {
		return {kind = .No_Memory, message = "out of memory"}
	}
	out.name = cp
	out.owned = true
	out.allocator = allocator
	return out
}

@(private, optimization_mode = "favor_size")
make_error_node :: proc(
	kind: Error_Kind,
	message: string,
	allocator: runtime.Allocator,
	doc: ^tape.Document,
	node: tape.Node_Index,
	name := "",
) -> Error {
	if doc == nil || node == tape.NO_NODE || int(node) >= len(doc.nodes) {
		return make_error(kind, message, allocator, nil, 0, name)
	}
	return make_error(kind, message, allocator, doc.src, doc.nodes[node].lo, name)
}
