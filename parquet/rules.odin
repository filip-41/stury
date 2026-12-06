package parquet

import "base:runtime"
import "core:strings"
import "stury:lib/schema/rules"

// Maps Parquet `Schema_Element` trees (flat & nested Struct/List/Map) into stury `rules.Description`.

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

@(private = "file", require_results)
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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
