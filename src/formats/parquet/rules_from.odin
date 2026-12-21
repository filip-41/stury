package parquet

import "base:runtime"
import "core:strings"
import "stury:lib/schema/rules"

// Maps tabular stury `rules.Description` (flat or nested Struct/List/Map) into Parquet `[]Schema_Element`.

@(private, require_results)
push_schema_elem :: proc(out: ^[dynamic]Schema_Element, name: string, se: Schema_Element, a: runtime.Allocator) -> runtime.Allocator_Error {
	cp := strings.clone(name, a) or_return
	elem := se
	elem.name = cp
	if _, aerr := append(out, elem); aerr != nil {
		delete(cp, a)
		return aerr
	}
	return nil
}

// Converts a tabular `rules.Description` (flat or nested Struct/List/Map) into a Parquet `[]Schema_Element`
// (index 0 = root `schema` group). Supported `Decimal` bounds: `1 <= precision <= 76`, `0 <= scale <= 76`.
// An `Object` with both `members` and `additional` emits a closed Struct. Free with `destroy_schema_elements`.
@(require_results)
from_rules_description :: proc(
	d: ^rules.Description,
	allocator := context.allocator,
) -> (
	elems: []Schema_Element,
	err: rules.Schema_Map_Error,
) {
	row_idx, obj, ok := rules.tabular_row_object(d)
	if !ok { return nil, .Not_A_Table }
	if len(obj.members) > int(max(i32)) { return nil, .Unsupported_Rule }

	list := make([dynamic]Schema_Element, allocator)
	defer if err != .None {
		destroy_schema_elements(list[:], allocator)
	}

	if push_schema_elem(&list, "schema", {repetition = .None, converted = .None, num_children = i32(len(obj.members)), has_children = true}, allocator) != nil {
		return nil, .Out_Of_Memory
	}

	visited, verr := make([]bool, len(d.nodes), allocator)
	if verr != nil { return nil, .Out_Of_Memory }
	defer delete(visited, allocator)
	visited[row_idx] = true

	for m in obj.members {
		append_rule_schema_elements(d, m.name, m.node, m.required, 0, visited, &list, allocator) or_return
	}
	shrink(&list)
	return list[:], .None
}

@(private = "file", require_results)
append_rule_schema_elements :: proc(
	d: ^rules.Description,
	name: string,
	node_ref: rules.Node_Index,
	required: bool,
	depth: int,
	visited: []bool,
	out: ^[dynamic]Schema_Element,
	allocator: runtime.Allocator,
) -> rules.Schema_Map_Error {
	id, ok := rules.enter_rule_node(d, node_ref, depth, visited)
	if !ok {
		return .Unsupported_Rule
	}
	defer visited[id] = false
	n := &d.nodes[id]
	nullable := !required || (.Null in n.kinds)
	rep := Repetition_Type.Optional if nullable else .Required
	non_null := n.kinds - {.Null}

	// Nested Struct (`Object` with explicit `members`).
	if non_null == {.Object} && n.object >= 0 && int(n.object) < len(d.objects) {
		obj := &d.objects[n.object]
		if len(obj.members) > 0 {
			if len(obj.members) > int(max(i32)) { return .Unsupported_Rule }
			if push_schema_elem(out, name, {repetition = rep, converted = .None, num_children = i32(len(obj.members)), has_children = true}, allocator) != nil {
				return .Out_Of_Memory
			}
			for cm in obj.members {
				append_rule_schema_elements(d, cm.name, cm.node, cm.required, depth + 1, visited, out, allocator) or_return
			}
			return .None
		}
		// String-keyed Map (`Object` with `additional` value rule).
		if obj.additional != rules.NONE {
			if push_schema_elem(out, name, {repetition = rep, converted = .Map, logical = {kind = .Map}, num_children = 1, has_children = true}, allocator) != nil ||
			   push_schema_elem(out, "key_value", {repetition = .Repeated, converted = .Map_Key_Value, num_children = 2, has_children = true}, allocator) != nil ||
			   push_schema_elem(out, "key", {has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}}, allocator) != nil {
				return .Out_Of_Memory
			}
			return append_rule_schema_elements(d, "value", obj.additional, true, depth + 1, visited, out, allocator)
		}
	}

	// Nested 3-level LIST (`Array` with `items`).
	if non_null == {.Array} && n.array >= 0 && int(n.array) < len(d.arrays) {
		arr := &d.arrays[n.array]
		if arr.items != rules.NONE {
			if push_schema_elem(out, name, {repetition = rep, converted = .List, logical = {kind = .List}, num_children = 1, has_children = true}, allocator) != nil ||
			   push_schema_elem(out, "list", {repetition = .Repeated, converted = .None, num_children = 1, has_children = true}, allocator) != nil {
				return .Out_Of_Memory
			}
			return append_rule_schema_elements(d, "element", arr.items, true, depth + 1, visited, out, allocator)
		}
	}

	se := Schema_Element{has_type = true, repetition = rep, converted = .None}
	if !map_rule_to_parquet_type(n, &se) {
		return .Unsupported_Rule
	}
	if push_schema_elem(out, name, se, allocator) != nil {
		return .Out_Of_Memory
	}
	return .None
}

destroy_schema_elements :: proc(elems: []Schema_Element, allocator := context.allocator) {
	for se in elems {
		delete(se.name, allocator)
	}
	delete(elems, allocator)
}

@(private = "file", require_results)
map_rule_to_parquet_type :: proc "contextless" (n: ^rules.Node, se: ^Schema_Element) -> bool {
	if n.scalar.kind != .None {
		#partial switch n.scalar.kind {
		case .Int8:
			se.phys_type, se.converted, se.logical = .Int32, .Int_8, {kind = .Integer, bit_width = 8, is_signed = true}
			return true
		case .Int16:
			se.phys_type, se.converted, se.logical = .Int32, .Int_16, {kind = .Integer, bit_width = 16, is_signed = true}
			return true
		case .Int32:
			se.phys_type, se.converted, se.logical = .Int32, .Int_32, {kind = .Integer, bit_width = 32, is_signed = true}
			return true
		case .Int64:
			se.phys_type, se.converted, se.logical = .Int64, .Int_64, {kind = .Integer, bit_width = 64, is_signed = true}
			return true
		case .UInt8:
			se.phys_type, se.converted, se.logical = .Int32, .Uint_8, {kind = .Integer, bit_width = 8, is_signed = false}
			return true
		case .UInt16:
			se.phys_type, se.converted, se.logical = .Int32, .Uint_16, {kind = .Integer, bit_width = 16, is_signed = false}
			return true
		case .UInt32:
			se.phys_type, se.converted, se.logical = .Int32, .Uint_32, {kind = .Integer, bit_width = 32, is_signed = false}
			return true
		case .UInt64:
			se.phys_type, se.converted, se.logical = .Int64, .Uint_64, {kind = .Integer, bit_width = 64, is_signed = false}
			return true
		case .F16, .F32:
			se.phys_type = .Float
			return true
		case .F64:
			se.phys_type = .Double
			return true
		case .Decimal:
			p := i32(n.scalar.precision)
			sc := i32(n.scalar.scale)
			if p <= 0 || p > 76 || sc > 76 { return false }
			se.phys_type = .Int32 if p <= 9 else .Int64 if p <= 18 else .Fixed_Len_Byte_Array
			if se.phys_type == .Fixed_Len_Byte_Array { se.type_length = 32 if p > 38 else 16 }
			se.converted = .Decimal
			se.precision, se.scale = p, sc
			se.logical = {kind = .Decimal, precision = p, scale = sc}
			return true
		case .Date:
			se.phys_type, se.converted, se.logical = .Int32, .Date, {kind = .Date}
			return true
		case .Time:
			se.phys_type = .Int64
			se.converted = .Time_Micros if n.scalar.with_tz else .None
			se.logical = {kind = .Time, is_utc = n.scalar.with_tz, time_unit = .Micros}
			return true
		case .Timestamp:
			se.phys_type = .Int64
			se.converted = .Timestamp_Micros if n.scalar.with_tz else .None
			se.logical = {kind = .Timestamp, is_utc = n.scalar.with_tz, time_unit = .Micros}
			return true
		}
	}

	non_null := n.kinds - {.Null}
	switch {
	case non_null == {}:
		se.phys_type = .Int32
		se.logical = {kind = .Null}
		return true
	case non_null == {.Bool}:
		se.phys_type = .Boolean
		return true
	case non_null == {.Integer}:
		se.phys_type = .Int64
		return true
	case non_null == {.Number} || non_null == {.Integer, .Number}:
		se.phys_type = .Double
		return true
	case non_null == {.String}:
		switch n.rules.format {
		case "uuid":
			se.phys_type = .Fixed_Len_Byte_Array
			se.type_length = 16
			se.logical = {kind = .Uuid}
			return true
		case "date":
			se.phys_type, se.converted, se.logical = .Int32, .Date, {kind = .Date}
			return true
		case "date-time":
			se.phys_type, se.converted, se.logical = .Int64, .Timestamp_Micros, {kind = .Timestamp, is_utc = true, time_unit = .Micros}
			return true
		case "time":
			se.phys_type, se.converted, se.logical = .Int64, .None, {kind = .Time, is_utc = false, time_unit = .Micros}
			return true
		}
		se.phys_type = .Byte_Array
		se.converted = .Utf8
		se.logical = {kind = .String}
		return true
	case non_null == {.Bytes} || non_null == {.Bytes, .String}:
		if non_null == {.Bytes} && n.rules.min_length > 0 && n.rules.max_length == n.rules.min_length && n.rules.min_length <= u64(max(i32)) {
			se.phys_type = .Fixed_Len_Byte_Array
			se.type_length = i32(n.rules.min_length)
		} else {
			se.phys_type = .Byte_Array
		}
		return true
	}
	return false
}
