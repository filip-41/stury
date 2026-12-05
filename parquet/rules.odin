package parquet

import "base:runtime"
import "core:strings"
import "stury:lib/schema/rules"

// Bidirectional schema mapping between Parquet `Schema_Element` trees (flat & nested Struct/List/Map)
// and stury's `rules.Description`.

Schema_Map_Error :: enum u8 {
	None,
	Out_Of_Memory,
	Not_A_Table,
	Unsupported_Rule,
}

// Converts a Parquet schema (`File_Meta_Data.schema`, where index 0 is the root message group)
// into a `rules.Description` representing an array of row objects (or one row object when `!as_array`).
// Supports flat columns as well as nested Struct, List (2-level & 3-level), Map, and Repeated groups.
@(require_results)
to_rules_description :: proc(
	schema: []Schema_Element,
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

	row_idx: rules.Node_Index
	if len(schema) > 0 && schema[0].has_children {
		meta := File_Meta_Data{schema = schema}
		tree, terr := build_schema_tree(&meta, 128, allocator)
		if terr == nil {
			defer destroy_schema_tree(&tree)
			row_idx = build_schema_node_rule(&d, schema, &tree, tree.root, true, allocator) or_return
		} else if aerr, is_alloc := terr.(runtime.Allocator_Error); is_alloc {
			return {}, aerr
		} else {
			// Fallback to flat leaf scan if caller passed a partial/rootless schema.
			row_idx = build_flat_row_rule(&d, schema[1:], allocator) or_return
		}
	} else {
		row_idx = build_flat_row_rule(&d, schema, allocator) or_return
	}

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

@(private, require_results)
build_flat_row_rule :: proc(d: ^rules.Description, leaves: []Schema_Element, allocator: runtime.Allocator) -> (row_idx: rules.Node_Index, err: runtime.Allocator_Error) {
	members := make([]rules.Member, len(leaves), allocator) or_return
	ok := false
	defer if !ok { delete(members, allocator) }
	for &se, i in leaves {
		cn := build_column_rule(d, &se) or_return
		name := keep_text(d, se.name, allocator) or_return
		members[i] = {name = name, node = cn, required = se.repetition == .Required}
	}
	add_idx := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1}) or_return
	obj_idx := i32(len(d.objects))
	append(&d.objects, rules.Object{members = members, additional = add_idx, keys = rules.NONE}) or_return
	ok = true
	row_idx = rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = obj_idx}) or_return
	return row_idx, nil
}

@(private, require_results)
build_schema_node_rule :: proc(
	d: ^rules.Description,
	schema: []Schema_Element,
	tree: ^Schema_Tree,
	node_idx: int,
	is_root: bool,
	allocator: runtime.Allocator,
) -> (idx: rules.Node_Index, err: runtime.Allocator_Error) {
	sn := &tree.nodes[node_idx]
	se := &schema[sn.elem_idx]
	nullable := !is_root && se.repetition == .Optional

	switch sn.kind {
	case .Leaf:
		return build_column_rule(d, se)
	case .Struct:
		members := make([]rules.Member, len(sn.children), allocator) or_return
		ok := false
		defer if !ok { delete(members, allocator) }
		for cidx, i in sn.children {
			cn := &tree.nodes[cidx]
			cse := &schema[cn.elem_idx]
			child_rule := build_schema_node_rule(d, schema, tree, cidx, false, allocator) or_return
			name := keep_text(d, cn.name, allocator) or_return
			members[i] = {name = name, node = child_rule, required = cse.repetition != .Optional}
		}
		add_idx := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1}) or_return
		obj_idx := i32(len(d.objects))
		append(&d.objects, rules.Object{members = members, additional = add_idx, keys = rules.NONE}) or_return
		ok = true
		n := rules.Node{kinds = {.Object}, array = -1, object = obj_idx}
		if nullable { n.kinds += {.Null} }
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .List, .Repeated:
		item_rule := build_schema_node_rule(d, schema, tree, sn.children[0], false, allocator) or_return
		arr_idx := i32(len(d.arrays))
		append(&d.arrays, rules.Array{items = item_rule}) or_return
		n := rules.Node{kinds = {.Array}, array = arr_idx, object = -1}
		if sn.kind == .List && nullable { n.kinds += {.Null} }
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .Map:
		val_rule := build_schema_node_rule(d, schema, tree, sn.children[1], false, allocator) or_return
		if sn.map_str_keys {
			obj_idx := i32(len(d.objects))
			append(&d.objects, rules.Object{additional = val_rule, keys = rules.NONE}) or_return
			n := rules.Node{kinds = {.Object}, array = -1, object = obj_idx}
			if nullable { n.kinds += {.Null} }
			idx = rules.Node_Index(len(d.nodes))
			append(&d.nodes, n) or_return
			return idx, nil
		}
		key_rule := build_schema_node_rule(d, schema, tree, sn.children[0], false, allocator) or_return
		members := make([]rules.Member, 2, allocator) or_return
		ok := false
		defer if !ok { delete(members, allocator) }
		kname := keep_text(d, tree.nodes[sn.children[0]].name, allocator) or_return
		vname := keep_text(d, tree.nodes[sn.children[1]].name, allocator) or_return
		members[0] = {name = kname, node = key_rule, required = true}
		members[1] = {name = vname, node = val_rule, required = schema[tree.nodes[sn.children[1]].elem_idx].repetition != .Optional}
		add_idx := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1}) or_return
		obj_idx := i32(len(d.objects))
		append(&d.objects, rules.Object{members = members, additional = add_idx, keys = rules.NONE}) or_return
		ok = true
		entry_idx := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = obj_idx}) or_return
		arr_idx := i32(len(d.arrays))
		append(&d.arrays, rules.Array{items = entry_idx}) or_return
		n := rules.Node{kinds = {.Array}, array = arr_idx, object = -1}
		if nullable { n.kinds += {.Null} }
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	}
	return rules.NONE, nil
}

@(private, require_results)
keep_text :: proc(d: ^rules.Description, s: string, a: runtime.Allocator) -> (out: string, err: runtime.Allocator_Error) {
	if len(s) == 0 {
		return "", nil
	}
	cp := strings.clone(s, a) or_return
	if _, aerr := append(&d.texts, cp); aerr != nil {
		delete(cp, a)
		return "", aerr
	}
	return cp, nil
}

@(private, require_results)
build_column_rule :: proc(d: ^rules.Description, se: ^Schema_Element) -> (idx: rules.Node_Index, err: runtime.Allocator_Error) {
	n := rules.Node{array = -1, object = -1}
	if se.repetition == .Optional {
		n.kinds += {.Null}
	}

	switch se.logical.kind {
	case .String, .Json, .Enum:
		n.kinds += {.String}
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .Uuid:
		n.kinds += {.String}
		n.rules.format = "uuid"
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .Null:
		n.kinds = {.Null}
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .Date:
		n.kinds += {.String}
		n.scalar.kind = .Date
		n.rules.format = "date"
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .Time:
		n.kinds += {.String}
		n.scalar = {kind = .Time, with_tz = se.logical.is_utc}
		n.rules.format = "time"
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .Timestamp:
		n.kinds += {.String}
		n.scalar = {kind = .Timestamp, with_tz = se.logical.is_utc}
		n.rules.format = "date-time"
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .Decimal:
		n.kinds += {.Number}
		n.scalar = {kind = .Decimal, precision = u8(clamp(se.logical.precision, 0, 255)), scale = u8(clamp(se.logical.scale, 0, 255))}
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .Integer:
		n.kinds += {.Integer}
		n.integer_spelled = true
		if se.logical.is_signed {
			switch se.logical.bit_width {
			case 8:  n.scalar.kind = .Int8;  n.rules.minimum, n.rules.maximum = "-128", "127"
			case 16: n.scalar.kind = .Int16; n.rules.minimum, n.rules.maximum = "-32768", "32767"
			case 32: n.scalar.kind = .Int32; n.rules.minimum, n.rules.maximum = "-2147483648", "2147483647"
			case 64: n.scalar.kind = .Int64; n.rules.minimum, n.rules.maximum = "-9223372036854775808", "9223372036854775807"
			}
		} else {
			switch se.logical.bit_width {
			case 8:  n.scalar.kind = .UInt8;  n.rules.minimum, n.rules.maximum = "0", "255"
			case 16: n.scalar.kind = .UInt16; n.rules.minimum, n.rules.maximum = "0", "65535"
			case 32: n.scalar.kind = .UInt32; n.rules.minimum, n.rules.maximum = "0", "4294967295"
			case 64: n.scalar.kind = .UInt64; n.rules.minimum, n.rules.maximum = "0", "18446744073709551615"
			}
		}
		idx = rules.Node_Index(len(d.nodes))
		append(&d.nodes, n) or_return
		return idx, nil
	case .None, .Map, .List, .Bson:
	}

	switch se.phys_type {
	case .Boolean:
		n.kinds += {.Bool}
	case .Int32:
		if se.converted == .Date {
			n.kinds += {.String}
			n.scalar.kind = .Date
			n.rules.format = "date"
		} else if se.converted == .Time_Millis {
			n.kinds += {.String}
			n.scalar = {kind = .Time, with_tz = true}
			n.rules.format = "time"
		} else if se.converted == .Decimal {
			n.kinds += {.Number}
			n.scalar = {kind = .Decimal, precision = u8(clamp(se.precision, 0, 255)), scale = u8(clamp(se.scale, 0, 255))}
		} else {
			n.kinds += {.Integer}
			n.integer_spelled = true
			#partial switch se.converted {
			case .Int_8:   n.scalar.kind = .Int8;   n.rules.minimum, n.rules.maximum = "-128", "127"
			case .Int_16:  n.scalar.kind = .Int16;  n.rules.minimum, n.rules.maximum = "-32768", "32767"
			case .Uint_8:  n.scalar.kind = .UInt8;  n.rules.minimum, n.rules.maximum = "0", "255"
			case .Uint_16: n.scalar.kind = .UInt16; n.rules.minimum, n.rules.maximum = "0", "65535"
			case .Uint_32: n.scalar.kind = .UInt32; n.rules.minimum, n.rules.maximum = "0", "4294967295"
			case:          n.scalar.kind = .Int32;  n.rules.minimum, n.rules.maximum = "-2147483648", "2147483647"
			}
		}
	case .Int64:
		if se.converted == .Timestamp_Millis || se.converted == .Timestamp_Micros {
			n.kinds += {.String}
			n.scalar = {kind = .Timestamp, with_tz = true}
			n.rules.format = "date-time"
		} else if se.converted == .Time_Micros {
			n.kinds += {.String}
			n.scalar = {kind = .Time, with_tz = true}
			n.rules.format = "time"
		} else if se.converted == .Decimal {
			n.kinds += {.Number}
			n.scalar = {kind = .Decimal, precision = u8(clamp(se.precision, 0, 255)), scale = u8(clamp(se.scale, 0, 255))}
		} else {
			n.kinds += {.Integer}
			n.integer_spelled = true
			if se.converted == .Uint_64 {
				n.scalar.kind = .UInt64
				n.rules.minimum, n.rules.maximum = "0", "18446744073709551615"
			} else {
				n.scalar.kind = .Int64
				n.rules.minimum, n.rules.maximum = "-9223372036854775808", "9223372036854775807"
			}
		}
	case .Int96:
		n.kinds += {.Bytes}
		n.rules.min_length = 12
		n.rules.max_length = 12
	case .Float:
		n.kinds += {.Number}
		n.scalar.kind = .F32
	case .Double:
		n.kinds += {.Number}
		n.scalar.kind = .F64
	case .Byte_Array:
		if schema_element_is_utf8(se) {
			n.kinds += {.String}
		} else {
			n.kinds += {.Bytes}
		}
	case .Fixed_Len_Byte_Array:
		if se.converted == .Decimal {
			n.kinds += {.Number}
			n.scalar = {kind = .Decimal, precision = u8(clamp(se.precision, 0, 255)), scale = u8(clamp(se.scale, 0, 255))}
		} else {
			n.kinds += {.Bytes}
			if se.type_length > 0 {
				n.rules.min_length = u64(se.type_length)
				n.rules.max_length = u64(se.type_length)
			}
		}
	}
	idx = rules.Node_Index(len(d.nodes))
	append(&d.nodes, n) or_return
	return idx, nil
}

// Converts a tabular `rules.Description` (flat or nested Struct/List/Map) into a Parquet `[]Schema_Element`
// (index 0 = root `schema` group). Free with `destroy_schema_elements`.
@(require_results)
from_rules_description :: proc(
	d: ^rules.Description,
	allocator := context.allocator,
) -> (
	elems: []Schema_Element,
	err: Schema_Map_Error,
) {
	if d == nil || d.root == rules.NONE || int(d.root) >= len(d.nodes) {
		return nil, .Not_A_Table
	}
	root_idx, _ := rules.ref_end(d, d.root)
	if root_idx == rules.NONE { return nil, .Not_A_Table }
	row_idx := root_idx
	rn := &d.nodes[root_idx]
	if .Array in rn.kinds && rn.array >= 0 {
		arr := &d.arrays[rn.array]
		if arr.items == rules.NONE { return nil, .Not_A_Table }
		row_idx, _ = rules.ref_end(d, arr.items)
	}
	if row_idx == rules.NONE || int(row_idx) >= len(d.nodes) { return nil, .Not_A_Table }
	row_node := &d.nodes[row_idx]
	if row_node.object < 0 { return nil, .Not_A_Table }
	obj := &d.objects[row_node.object]

	list := make([dynamic]Schema_Element, allocator)
	defer if err != .None {
		destroy_schema_elements(list[:], allocator)
	}

	root_name, rnerr := strings.clone("schema", allocator)
	if rnerr != nil { return nil, .Out_Of_Memory }
	if _, aerr := append(&list, Schema_Element{
		name         = root_name,
		repetition   = .None,
		converted    = .None,
		num_children = i32(len(obj.members)),
		has_children = true,
	}); aerr != nil {
		delete(root_name, allocator)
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

@(private, require_results)
append_rule_schema_elements :: proc(
	d: ^rules.Description,
	name: string,
	node_ref: rules.Node_Index,
	required: bool,
	depth: int,
	visited: []bool,
	out: ^[dynamic]Schema_Element,
	allocator: runtime.Allocator,
) -> Schema_Map_Error {
	if depth > 64 {
		return .Unsupported_Rule
	}
	id, _ := rules.ref_end(d, node_ref)
	if id == rules.NONE || int(id) >= len(d.nodes) {
		return .Unsupported_Rule
	}
	if visited[id] {
		return .Unsupported_Rule
	}
	visited[id] = true
	defer visited[id] = false
	n := &d.nodes[id]
	nullable := !required || (.Null in n.kinds)
	rep := Repetition_Type.Optional if nullable else .Required
	non_null := n.kinds - {.Null}

	// Nested Struct (`Object` with explicit `members`).
	if non_null == {.Object} && n.object >= 0 {
		obj := &d.objects[n.object]
		if len(obj.members) > 0 {
			cname, cerr := strings.clone(name, allocator)
			if cerr != nil { return .Out_Of_Memory }
			if _, aerr := append(out, Schema_Element{
				name         = cname,
				repetition   = rep,
				converted    = .None,
				num_children = i32(len(obj.members)),
				has_children = true,
			}); aerr != nil {
				delete(cname, allocator)
				return .Out_Of_Memory
			}
			for cm in obj.members {
				append_rule_schema_elements(d, cm.name, cm.node, cm.required, depth + 1, visited, out, allocator) or_return
			}
			return .None
		}
		// String-keyed Map (`Object` with `additional` value rule).
		if obj.additional != rules.NONE {
			mname, merr := strings.clone(name, allocator)
			if merr != nil { return .Out_Of_Memory }
			if _, aerr := append(out, Schema_Element{
				name         = mname,
				repetition   = rep,
				converted    = .Map,
				logical      = {kind = .Map},
				num_children = 1,
				has_children = true,
			}); aerr != nil {
				delete(mname, allocator)
				return .Out_Of_Memory
			}
			kvname, kverr := strings.clone("key_value", allocator)
			if kverr != nil { return .Out_Of_Memory }
			if _, aerr := append(out, Schema_Element{
				name         = kvname,
				repetition   = .Repeated,
				converted    = .Map_Key_Value,
				num_children = 2,
				has_children = true,
			}); aerr != nil {
				delete(kvname, allocator)
				return .Out_Of_Memory
			}
			kname, kerr := strings.clone("key", allocator)
			if kerr != nil { return .Out_Of_Memory }
			if _, aerr := append(out, Schema_Element{
				name       = kname,
				has_type   = true,
				phys_type  = .Byte_Array,
				repetition = .Required,
				converted  = .Utf8,
				logical    = {kind = .String},
			}); aerr != nil {
				delete(kname, allocator)
				return .Out_Of_Memory
			}
			append_rule_schema_elements(d, "value", obj.additional, true, depth + 1, visited, out, allocator) or_return
			return .None
		}
	}

	// Nested 3-level LIST (`Array` with `items`).
	if non_null == {.Array} && n.array >= 0 {
		arr := &d.arrays[n.array]
		if arr.items != rules.NONE {
			lname, lerr := strings.clone(name, allocator)
			if lerr != nil { return .Out_Of_Memory }
			if _, aerr := append(out, Schema_Element{
				name         = lname,
				repetition   = rep,
				converted    = .List,
				logical      = {kind = .List},
				num_children = 1,
				has_children = true,
			}); aerr != nil {
				delete(lname, allocator)
				return .Out_Of_Memory
			}
			wname, werr := strings.clone("list", allocator)
			if werr != nil { return .Out_Of_Memory }
			if _, aerr := append(out, Schema_Element{
				name         = wname,
				repetition   = .Repeated,
				converted    = .None,
				num_children = 1,
				has_children = true,
			}); aerr != nil {
				delete(wname, allocator)
				return .Out_Of_Memory
			}
			append_rule_schema_elements(d, "element", arr.items, true, depth + 1, visited, out, allocator) or_return
			return .None
		}
	}

	cname, cerr := strings.clone(name, allocator)
	if cerr != nil { return .Out_Of_Memory }
	se := Schema_Element{
		name       = cname,
		has_type   = true,
		repetition = rep,
		converted  = .None,
	}
	if !map_rule_to_parquet_type(n, &se) {
		delete(cname, allocator)
		return .Unsupported_Rule
	}
	if _, aerr := append(out, se); aerr != nil {
		delete(cname, allocator)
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

@(private, require_results)
map_rule_to_parquet_type :: proc "contextless" (n: ^rules.Node, se: ^Schema_Element) -> bool {
	if n.scalar.kind != .None {
		switch n.scalar.kind {
		case .None:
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
			se.phys_type = .Int32 if p <= 9 else .Int64 if p <= 18 else .Fixed_Len_Byte_Array
			if se.phys_type == .Fixed_Len_Byte_Array { se.type_length = 16 }
			se.converted = .Decimal
			se.precision, se.scale = p, sc
			se.logical = {kind = .Decimal, precision = p, scale = sc}
			return true
		case .Date:
			se.phys_type, se.converted, se.logical = .Int32, .Date, {kind = .Date}
			return true
		case .Time:
			se.phys_type, se.converted, se.logical = .Int64, .Time_Micros, {kind = .Time, is_utc = n.scalar.with_tz, time_unit = .Micros}
			return true
		case .Timestamp:
			se.phys_type, se.converted, se.logical = .Int64, .Timestamp_Micros, {kind = .Timestamp, is_utc = n.scalar.with_tz, time_unit = .Micros}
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
		if n.rules.format == "uuid" {
			se.phys_type = .Fixed_Len_Byte_Array
			se.type_length = 16
			se.logical = {kind = .Uuid}
			return true
		}
		se.phys_type = .Byte_Array
		se.converted = .Utf8
		se.logical = {kind = .String}
		return true
	case non_null == {.Bytes}:
		if n.rules.min_length > 0 && n.rules.max_length == n.rules.min_length && n.rules.min_length <= u64(max(i32)) {
			se.phys_type = .Fixed_Len_Byte_Array
			se.type_length = i32(n.rules.min_length)
		} else {
			se.phys_type = .Byte_Array
		}
		return true
	}
	return false
}
