package arrow

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// Bidirectional schema mapping between Apache Arrow `Schema` and stury's `rules.Description`.

Schema_Map_Error :: enum u8 {
	None,
	Out_Of_Memory,
	Not_A_Table,
	Unsupported_Rule,
}

// Extracts a `rules.Description` directly from an Arrow IPC File or Stream's Schema metadata
// without decompressing or decoding any RecordBatch data.
@(require_results)
schema_description :: proc(
	src: []u8,
	spec := Spec.File,
	as_array := true,
	allocator := context.allocator,
) -> (d: rules.Description, err: tape.Error) {
	s := parse_schema_only(src, spec, allocator) or_return
	defer destroy_schema(&s)
	aerr: runtime.Allocator_Error
	d, aerr = to_rules_description(&s, as_array, allocator)
	if aerr != nil {
		return {}, aerr
	}
	return d, nil
}

// Converts an Arrow `Schema` into a `rules.Description` representing an array of row objects
// (or a single row object when `as_array == false`).
@(require_results)
to_rules_description :: proc(
	schema: ^Schema,
	as_array := true,
	allocator := context.allocator,
) -> (
	out: rules.Description,
	err: runtime.Allocator_Error,
) {
	d := rules.Description{allocator = allocator, root = rules.NONE}
	d.nodes.allocator = allocator
	d.arrays.allocator = allocator
	d.objects.allocator = allocator
	d.texts.allocator = allocator
	d.anchors.allocator = allocator
	d.roots.allocator = allocator
	d.bases.allocator = allocator
	d.owned_values.allocator = allocator
	nm, nm_err := make(map[rules.Node_Index]string, 4, allocator)
	if nm_err != nil {
		return {}, nm_err
	}
	d.names = nm
	defer if err != nil {
		rules.description_destroy(&d)
	}

	row_idx := build_struct_rules(&d, schema.fields, false, 0, allocator) or_return
	if !as_array {
		d.root = row_idx
		return d, nil
	}
	arr_idx := i32(len(d.arrays))
	append(&d.arrays, rules.Array{items = row_idx}) or_return
	root_idx := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Array}, array = arr_idx, object = -1}) or_return
	d.root = root_idx
	return d, nil
}

@(private = "file", require_results)
keep_text :: proc(d: ^rules.Description, s: string, a: runtime.Allocator) -> (out: string, err: runtime.Allocator_Error) {
	if len(s) == 0 {
		return "", nil
	}
	cp, cerr := strings.clone(s, a)
	if cerr != nil || len(cp) != len(s) || raw_data(cp) == nil {
		delete(cp, a)
		return "", cerr if cerr != nil else .Out_Of_Memory
	}
	if _, aerr := append(&d.texts, cp); aerr != nil {
		delete(cp, a)
		return "", aerr
	}
	return cp, nil
}

@(private = "file", require_results)
build_struct_rules :: proc(d: ^rules.Description, fields: []Field, nullable: bool, depth: int, a: runtime.Allocator) -> (idx: rules.Node_Index, err: runtime.Allocator_Error) {
	if depth > 64 {
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1}) or_return
		return idx, nil
	}
	members := alloc_slice(rules.Member, len(fields), a) or_return
	ok := false
	defer if !ok {
		delete(members, a)
	}
	for &f, i in fields {
		cn := build_field_rules(d, &f, depth + 1, a) or_return
		name := keep_text(d, f.name, a) or_return
		members[i] = {name = name, node = cn, required = !f.nullable}
	}
	// Strict columns: disallow unknown members (`additional = Node{kinds = {}}`).
	add_idx := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1}) or_return

	obj_idx := i32(len(d.objects))
	append(&d.objects, rules.Object{members = members, additional = add_idx, keys = rules.NONE}) or_return
	ok = true

	kinds := rules.Kinds{.Object, .Null} if nullable else rules.Kinds{.Object}
	node_idx := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = kinds, array = -1, object = obj_idx}) or_return
	return node_idx, nil
}

@(private = "file", require_results)
build_field_rules :: proc(d: ^rules.Description, f: ^Field, depth: int, a: runtime.Allocator) -> (idx: rules.Node_Index, err: runtime.Allocator_Error) {
	if depth > 64 {
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1}) or_return
		return idx, nil
	}
	n := rules.Node{array = -1, object = -1}
	if f.nullable {
		n.kinds += {.Null}
	}
	#partial switch f.kind {
	case .Null:
		n.kinds = {.Null}
	case .Bool:
		n.kinds += {.Bool}
	case .Int:
		n.kinds += {.Integer}
		n.integer_spelled = true
		if f.is_signed {
			switch f.bit_width {
			case 8:  n.scalar.kind = .Int8;  n.rules.minimum, n.rules.maximum = "-128", "127"
			case 16: n.scalar.kind = .Int16; n.rules.minimum, n.rules.maximum = "-32768", "32767"
			case 32: n.scalar.kind = .Int32; n.rules.minimum, n.rules.maximum = "-2147483648", "2147483647"
			case 64: n.scalar.kind = .Int64; n.rules.minimum, n.rules.maximum = "-9223372036854775808", "9223372036854775807"
			}
		} else {
			switch f.bit_width {
			case 8:  n.scalar.kind = .UInt8;  n.rules.minimum, n.rules.maximum = "0", "255"
			case 16: n.scalar.kind = .UInt16; n.rules.minimum, n.rules.maximum = "0", "65535"
			case 32: n.scalar.kind = .UInt32; n.rules.minimum, n.rules.maximum = "0", "4294967295"
			case 64: n.scalar.kind = .UInt64; n.rules.minimum, n.rules.maximum = "0", "18446744073709551615"
			}
		}
	case .Floating_Point:
		n.kinds += {.Number}
		switch f.precision {
		case .Half:   n.scalar.kind = .F16
		case .Single: n.scalar.kind = .F32
		case .Double: n.scalar.kind = .F64
		}
	case .Utf8, .Large_Utf8:
		n.kinds += {.String}
	case .Binary, .Large_Binary:
		n.kinds += {.Bytes}
	case .Fixed_Size_Bin:
		n.kinds += {.Bytes}
		if f.bit_width > 0 {
			n.rules.min_length = u64(f.bit_width)
			n.rules.max_length = u64(f.bit_width)
		}
	case .Decimal:
		n.kinds += {.Number}
		n.scalar = {kind = .Decimal, precision = u8(clamp(f.dec_prec, 0, 255)), scale = u8(clamp(f.dec_scale, 0, 255))}
	case .Date:
		n.kinds += {.String}
		n.scalar.kind = .Date
		n.rules.format = "date"
	case .Time:
		n.kinds += {.String}
		n.scalar.kind = .Time
		n.rules.format = "time"
	case .Timestamp:
		n.kinds += {.String}
		n.scalar = {kind = .Timestamp, with_tz = len(f.timezone) > 0}
		n.rules.format = "date-time"
	case .List, .Large_List:
		item_idx := rules.NONE
		if len(f.children) > 0 {
			item_idx = build_field_rules(d, &f.children[0], depth + 1, a) or_return
		}
		arr_idx := i32(len(d.arrays))
		append(&d.arrays, rules.Array{items = item_idx}) or_return
		n.kinds += {.Array}
		n.array = arr_idx
	case .Fixed_Size_List:
		item_idx := rules.NONE
		if len(f.children) > 0 {
			item_idx = build_field_rules(d, &f.children[0], depth + 1, a) or_return
		}
		arr_idx := i32(len(d.arrays))
		append(&d.arrays, rules.Array{items = item_idx}) or_return
		n.kinds += {.Array}
		n.array = arr_idx
		if f.bit_width >= 0 {
			n.rules.min_items = u64(f.bit_width)
			n.rules.max_items = u64(f.bit_width)
		}
	case .Map:
		if len(f.children) == 1 && f.children[0].kind == .Struct && len(f.children[0].children) == 2 {
			kf := &f.children[0].children[0]
			vf := &f.children[0].children[1]
			if kf.kind == .Utf8 || kf.kind == .Large_Utf8 {
				val_idx := build_field_rules(d, vf, depth + 1, a) or_return
				obj_idx := i32(len(d.objects))
				append(&d.objects, rules.Object{additional = val_idx, keys = rules.NONE}) or_return
				n.kinds += {.Object}
				n.object = obj_idx
			} else {
				entry_idx := build_struct_rules(d, f.children[0].children, false, depth + 1, a) or_return
				arr_idx := i32(len(d.arrays))
				append(&d.arrays, rules.Array{items = entry_idx}) or_return
				n.kinds += {.Array}
				n.array = arr_idx
			}
		} else {
			n.kinds += {.Object}
		}
	case .Struct:
		return build_struct_rules(d, f.children, f.nullable, depth + 1, a)
	case:
		n.kinds = rules.EVERY_KIND
	}
	idx = rules.Node_Index(len(d.nodes))
	append(&d.nodes, n) or_return
	return idx, nil
}

// Converts a tabular `rules.Description` (either an object row or an array of object rows) into an Arrow `Schema`.
@(require_results)
from_rules_description :: proc(d: ^rules.Description, allocator := context.allocator) -> (Schema, Schema_Map_Error) {
	if d == nil || d.root == rules.NONE || int(d.root) >= len(d.nodes) {
		return {}, .Not_A_Table
	}
	root_idx, _ := rules.ref_end(d, d.root)
	if root_idx == rules.NONE {
		return {}, .Not_A_Table
	}
	row_idx := root_idx
	rn := &d.nodes[root_idx]
	if .Array in rn.kinds && rn.array >= 0 && int(rn.array) < len(d.arrays) {
		arr := &d.arrays[rn.array]
		if arr.items == rules.NONE {
			return {}, .Not_A_Table
		}
		row_idx, _ = rules.ref_end(d, arr.items)
	}
	if row_idx == rules.NONE || int(row_idx) >= len(d.nodes) {
		return {}, .Not_A_Table
	}
	row_node := &d.nodes[row_idx]
	if row_node.object < 0 || int(row_node.object) >= len(d.objects) {
		return {}, .Not_A_Table
	}
	obj := &d.objects[row_node.object]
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
		if f.kind == .List || f.kind == .Large_List || f.kind == .Fixed_Size_List || f.kind == .Struct || f.kind == .Map {
			s.has_nested = true
		}
		s.fields[i] = f
	}
	ok_ret = true
	return s, .None
}

@(private = "file", require_results)
field_from_rule :: proc(d: ^rules.Description, name: string, node_idx: rules.Node_Index, optional: bool, visited: []bool, depth: int, a: runtime.Allocator) -> (Field, Schema_Map_Error) {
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
		if aerr != nil || len(nc) != len(name) || raw_data(nc) == nil {
			delete(nc, a)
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
		switch n.scalar.kind {
		case .None:
		case .Int8:   f.kind, f.bit_width, f.is_signed = .Int, 8, true;   ok_ret = true; return f, .None
		case .Int16:  f.kind, f.bit_width, f.is_signed = .Int, 16, true;  ok_ret = true; return f, .None
		case .Int32:  f.kind, f.bit_width, f.is_signed = .Int, 32, true;  ok_ret = true; return f, .None
		case .Int64:  f.kind, f.bit_width, f.is_signed = .Int, 64, true;  ok_ret = true; return f, .None
		case .UInt8:  f.kind, f.bit_width, f.is_signed = .Int, 8, false;  ok_ret = true; return f, .None
		case .UInt16: f.kind, f.bit_width, f.is_signed = .Int, 16, false; ok_ret = true; return f, .None
		case .UInt32: f.kind, f.bit_width, f.is_signed = .Int, 32, false; ok_ret = true; return f, .None
		case .UInt64: f.kind, f.bit_width, f.is_signed = .Int, 64, false; ok_ret = true; return f, .None
		case .F16:    f.kind, f.precision = .Floating_Point, .Half;       ok_ret = true; return f, .None
		case .F32:    f.kind, f.precision = .Floating_Point, .Single;     ok_ret = true; return f, .None
		case .F64:    f.kind, f.precision = .Floating_Point, .Double;     ok_ret = true; return f, .None
		case .Decimal:
			f.kind = .Decimal
			f.dec_prec = i32(n.scalar.precision)
			f.dec_scale = i32(n.scalar.scale)
			f.bit_width = 128
			ok_ret = true
			return f, .None
		case .Date:
			f.kind = .Date
			f.date_unit = .Day
			ok_ret = true
			return f, .None
		case .Time:
			f.kind = .Time
			f.time_unit = .Microsecond
			f.bit_width = 64
			ok_ret = true
			return f, .None
		case .Timestamp:
			f.kind = .Timestamp
			f.time_unit = .Microsecond
			if n.scalar.with_tz {
				tz, terr := strings.clone("UTC", a)
				if terr != nil || len(tz) != 3 || raw_data(tz) == nil {
					delete(tz, a)
					return {}, .Out_Of_Memory
				}
				f.timezone = tz
			}
			ok_ret = true
			return f, .None
		}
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
			if terr != nil || len(tz) != 3 || raw_data(tz) == nil {
				delete(tz, a)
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
