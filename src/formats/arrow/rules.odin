package arrow

import "base:runtime"
import "core:strings"
import "stury:lib/schema/rules"

// Schema mapping from stury's `rules.Description` to Apache Arrow `Schema`.

// Converts a tabular `rules.Description` (either an object row or an array of object rows) into an Arrow `Schema`.
@(require_results)
from_rules_description :: proc(d: ^rules.Description, allocator := context.allocator) -> (Schema, rules.Schema_Map_Error) {
	row_idx, obj, ok := rules.tabular_row_object(d)
	if !ok {
		return {}, .Not_A_Table
	}
	s := Schema{allocator = allocator}
	fields, aerr := alloc_slice(Field, len(obj.members), allocator)
	if aerr != nil {
		return {}, .Out_Of_Memory
	}
	s.fields = fields
	ok_ret := false
	defer if !ok_ret {
		destroy_schema(&s)
	}
	visited, verr := alloc_slice(bool, len(d.nodes), allocator)
	if verr != nil {
		return {}, .Out_Of_Memory
	}
	defer delete(visited, allocator)
	visited[row_idx] = true
	for m, i in obj.members {
		f, ferr := field_from_rule(d, m.name, m.node, !m.required, visited, 1, allocator)
		if ferr != .None {
			return {}, ferr
		}
		if f.kind == .List || f.kind == .Struct {
			s.has_nested = true
		}
		s.fields[i] = f
	}
	ok_ret = true
	return s, .None
}

@(private = "file", require_results)
field_from_rule :: proc(d: ^rules.Description, name: string, node_idx: rules.Node_Index, optional: bool, visited: []bool, depth: int, a: runtime.Allocator) -> (Field, rules.Schema_Map_Error) {
	if depth > 64 {
		return {}, .Unsupported_Rule
	}
	id, _ := rules.ref_end(d, node_idx)
	if id == rules.NONE || int(id) >= len(d.nodes) {
		return {}, .Unsupported_Rule
	}
	if visited[id] {
		return {}, .Unsupported_Rule
	}
	visited[id] = true
	defer visited[id] = false
	n := &d.nodes[id]
	name_copy: string
	if len(name) > 0 {
		nc, aerr := strings.clone(name, a)
		if aerr != nil {
			return {}, .Out_Of_Memory
		}
		name_copy = nc
	}
	f := Field{name = name_copy, name_owned = len(name_copy) > 0, nullable = optional || (.Null in n.kinds)}
	ok_ret := false
	defer if !ok_ret {
		if f.name_owned { delete(f.name, a) }
		if len(f.timezone) > 0 { delete(f.timezone, a) }
		destroy_fields(f.children, a)
	}

	// Prefer explicit physical/logical `Scalar_Type` metadata when present (e.g. from SQL DDL or Arrow round-trip).
	if n.scalar.kind != .None {
		#partial switch n.scalar.kind {
		case .Int8:   f.kind, f.bit_width, f.is_signed = .Int, 8, true
		case .Int16:  f.kind, f.bit_width, f.is_signed = .Int, 16, true
		case .Int32:  f.kind, f.bit_width, f.is_signed = .Int, 32, true
		case .Int64:  f.kind, f.bit_width, f.is_signed = .Int, 64, true
		case .UInt8:  f.kind, f.bit_width, f.is_signed = .Int, 8, false
		case .UInt16: f.kind, f.bit_width, f.is_signed = .Int, 16, false
		case .UInt32: f.kind, f.bit_width, f.is_signed = .Int, 32, false
		case .UInt64: f.kind, f.bit_width, f.is_signed = .Int, 64, false
		case .F16:    f.kind, f.precision = .Floating_Point, .Half
		case .F32:    f.kind, f.precision = .Floating_Point, .Single
		case .F64:    f.kind, f.precision = .Floating_Point, .Double
		case .Decimal:
			f.kind = .Decimal
			f.dec_prec = i32(n.scalar.precision)
			f.dec_scale = i32(n.scalar.scale)
			f.bit_width = 256 if f.dec_prec > 38 else 128
		case .Date:
			f.kind = .Date
			f.date_unit = .Day
		case .Time:
			f.kind = .Time
			f.time_unit = .Microsecond
			f.bit_width = 64
		case .Timestamp:
			f.kind = .Timestamp
			f.time_unit = .Microsecond
			if n.scalar.with_tz {
				tz, terr := strings.clone("UTC", a)
				if terr != nil {
					return {}, .Out_Of_Memory
				}
				f.timezone = tz
			}
		}
		ok_ret = true
		return f, .None
	}

	non_null := n.kinds - {.Null}
	switch {
	case non_null == {}:
		f.kind = .Null
	case non_null == {.Bool}:
		f.kind = .Bool
	case non_null == {.Integer}:
		f.kind, f.bit_width, f.is_signed = .Int, 64, true
	case non_null == {.Number} || non_null == {.Integer, .Number}:
		f.kind, f.precision = .Floating_Point, .Double
	case non_null == {.String}:
		switch n.rules.format {
		case "date":
			f.kind = .Date
			f.date_unit = .Day
		case "date-time":
			f.kind = .Timestamp
			f.time_unit = .Microsecond
			tz, terr := strings.clone("UTC", a)
			if terr != nil {
				return {}, .Out_Of_Memory
			}
			f.timezone = tz
		case "time":
			f.kind = .Time
			f.time_unit = .Microsecond
			f.bit_width = 64
		case:
			f.kind = .Utf8
		}
	case non_null == {.Bytes} || non_null == {.Bytes, .String}:
		if non_null == {.Bytes} && n.rules.min_length > 0 && n.rules.max_length == n.rules.min_length && n.rules.min_length <= u64(max(i32)) {
			f.kind = .Fixed_Size_Bin
			f.bit_width = i32(n.rules.min_length)
		} else {
			f.kind = .Binary
		}
	case non_null == {.Array} && n.array >= 0 && int(n.array) < len(d.arrays):
		f.kind = .List
		arr := &d.arrays[n.array]
		if arr.items == rules.NONE {
			return {}, .Unsupported_Rule
		}
		children, cerr := alloc_slice(Field, 1, a)
		if cerr != nil { return {}, .Out_Of_Memory }
		f.children = children
		cf, cferr := field_from_rule(d, "item", arr.items, false, visited, depth + 1, a)
		if cferr != .None { return {}, cferr }
		f.children[0] = cf
	case non_null == {.Object} && n.object >= 0 && int(n.object) < len(d.objects):
		f.kind = .Struct
		obj := &d.objects[n.object]
		children, cerr := alloc_slice(Field, len(obj.members), a)
		if cerr != nil { return {}, .Out_Of_Memory }
		f.children = children
		for cm, ci in obj.members {
			cf, cferr := field_from_rule(d, cm.name, cm.node, !cm.required, visited, depth + 1, a)
			if cferr != .None { return {}, cferr }
			f.children[ci] = cf
		}
	case:
		return {}, .Unsupported_Rule
	}
	ok_ret = true
	return f, .None
}
