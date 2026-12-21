package ddl

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

Error_Kind :: enum u8 {
	None,
	Syntax,
	No_Table,
	Duplicate_Column,
	Bad_Check,
	Depth_Limit,
	No_Memory,
	Too_Large,
}

// What failed and where: `offset` in bytes, `line` and `col` (bytes) from 1, all 0 when the error has no place.
// `message` is a fixed text. `table` and `column` name what failed, and are
// the error's own when `owned`, freed by `error_destroy`.
Error :: struct {
	kind:      Error_Kind,
	owned:     bool,
	offset:    u32,
	line:      u32,
	col:       u32,
	message:   string,
	table:     string,
	column:    string,
	allocator: runtime.Allocator,
}

@(optimization_mode = "favor_size")
error_destroy :: proc(e: ^Error) {
	if e == nil {
		return
	}
	if e.owned {
		delete(e.table, e.allocator)
		delete(e.column, e.allocator)
	}
	e^ = {}
}

// An error at `offset` of `src`, or with no place when `src` is nil.
@(private, optimization_mode = "favor_size")
make_error :: proc(kind: Error_Kind, message: string, allocator: runtime.Allocator, src: []u8 = nil, offset: u32 = 0, table := "", column := "") -> Error {
	out := Error{kind = kind, message = message}
	if src != nil {
		clamped := u32(min(u64(offset), u64(len(src))))
		out.offset = clamped
		if place := tape.offset_place(src, nil, u64(clamped)); place.ok {
			out.line, out.col = u32(place.line), u32(place.col)
		}
	}
	if table == "" && column == "" {
		return out
	}
	e1, e2: runtime.Allocator_Error
	if table != "" {
		out.table, e1 = strings.clone(table, allocator)
		if e1 == nil && len(out.table) != len(table) {
			e1 = .Out_Of_Memory
		}
	}
	if column != "" {
		out.column, e2 = strings.clone(column, allocator)
		if e2 == nil && len(out.column) != len(column) {
			e2 = .Out_Of_Memory
		}
	}
	out.owned, out.allocator = true, allocator
	if e1 != nil || e2 != nil {
		error_destroy(&out)
		return {kind = .No_Memory, message = "out of memory"}
	}
	return out
}
