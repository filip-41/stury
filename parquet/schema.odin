package parquet

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Parquet schema tree builder supporting flat tables AND nested Struct / List (2-level & 3-level) /
// Map / Repeated groups with exact Dremel `max_def` and `max_rep` levels and strict depth enforcement.

@(private)
Node_Kind :: enum u8 {
	Leaf,
	Struct,
	List,
	Map,
	Repeated, // Bare REPEATED primitive or group (outside a LIST/MAP wrapper)
}

@(private)
Schema_Node :: struct {
	kind:              Node_Kind,
	name:              string,
	name_invalid_utf8: bool,
	elem_idx:          int, // index into `File_Meta_Data.schema`
	def_level:      u32,       // node's own max definition level (`def >= def_level` => present/non-null)
	rep_level:      u32,       // node's own max repetition level
	// For `.List` / `.Map`: definition & repetition levels of the inner repeated wrapper (`list` / `key_value`).
	inner_def:      u32,
	inner_rep:      u32,
	// Contiguous range `[leaf_lo ..< leaf_hi)` of leaves in `Schema_Tree.leaves` belonging to this subtree.
	leaf_lo:        int,
	leaf_hi:        int,
	// Indices into `Schema_Tree.nodes`:
	// - `.Struct`: struct fields
	// - `.List`:   1 child (element node)
	// - `.Map`:    2 children (`[0]` = key node, `[1]` = value node)
	// - `.Repeated`: 1 child (the inner single element node)
	children:       []int,
	map_str_keys:   bool, // true when `.Map` key is a UTF-8 string leaf
}

@(private)
Leaf_Info :: struct {
	elem:      ^Schema_Element,
	elem_idx:  int,
	max_def:   u32,
	max_rep:   u32,
	top_col:   int, // index among root's top-level columns
}

@(private)
Schema_Tree :: struct {
	nodes:      []Schema_Node,
	leaves:     []Leaf_Info,
	root:       int,
	is_flat:    bool,
	allocator:  runtime.Allocator,
}

@(private)
destroy_schema_tree :: proc(t: ^Schema_Tree) {
	if t == nil {
		return
	}
	a := t.allocator
	for &n in t.nodes {
		delete(n.children, a)
	}
	delete(t.nodes, a)
	delete(t.leaves, a)
	t^ = {}
}

// Validates row-group row count totals and column chunk counts against `tree`.
@(private, require_results)
validate_meta_rows :: proc "contextless" (meta: ^File_Meta_Data, n_leaves: int) -> tape.Error {
	sum := i64(0)
	for &rg in meta.row_groups {
		if rg.num_rows < 0 || rg.num_rows > i64(max(int)) || len(rg.columns) != n_leaves {
			return fault_at(0, .Bad_Schema)
		}
		if rg.num_rows > max(i64) - sum {
			return fault_at(0, .Bad_Schema)
		}
		sum += rg.num_rows
	}
	if sum != meta.num_rows {
		return fault_at(0, .Bad_Schema)
	}
	return nil
}

// Parses `meta.schema` preorder element list into a validated `Schema_Tree` with Dremel levels.
@(private, require_results)
build_schema_tree :: proc(
	meta: ^File_Meta_Data,
	max_depth: u64,
	allocator: runtime.Allocator,
) -> (tree: Schema_Tree, err: tape.Error) {
	if len(meta.schema) == 0 || !meta.schema[0].has_children || meta.schema[0].num_children < 0 {
		return {}, fault_at(0, .Bad_Schema)
	}

	nodes_dyn := make([dynamic]Schema_Node, allocator)
	leaves_dyn := make([dynamic]Leaf_Info, allocator)
	defer if err != nil {
		for &n in nodes_dyn { delete(n.children, allocator) }
		delete(nodes_dyn)
		delete(leaves_dyn)
	}

	cursor := 1
	root_n := int(meta.schema[0].num_children)
	if root_n > len(meta.schema) - 1 {
		return {}, fault_at(0, .Bad_Schema)
	}

	root_idx := len(nodes_dyn)
	if _, aerr := append(&nodes_dyn, Schema_Node{kind = .Struct, name = meta.schema[0].name, name_invalid_utf8 = meta.schema[0].name_invalid_utf8, elem_idx = 0}); aerr != nil {
		return {}, aerr
	}

	top_children, cerr := make([]int, root_n, allocator)
	if cerr != nil {
		return {}, cerr
	}
	nodes_dyn[root_idx].children = top_children

	is_flat := true
	for ci in 0 ..< root_n {
		child_idx := parse_schema_subtree(
			meta.schema,
			&cursor,
			0,
			0,
			ci,
			1,
			max_depth,
			&nodes_dyn,
			&leaves_dyn,
			allocator,
		) or_return
		nodes_dyn[root_idx].children[ci] = child_idx
		cn := &nodes_dyn[child_idx]
		if cn.kind != .Leaf || meta.schema[cn.elem_idx].repetition == .Repeated {
			is_flat = false
		}
	}
	if cursor != len(meta.schema) {
		return {}, fault_at(0, .Bad_Schema)
	}
	nodes_dyn[root_idx].leaf_lo = 0
	nodes_dyn[root_idx].leaf_hi = len(leaves_dyn)

	validate_meta_rows(meta, len(leaves_dyn)) or_return

	for &n in nodes_dyn {
		if n.elem_idx >= 0 && n.elem_idx < len(meta.schema) {
			n.name_invalid_utf8 = meta.schema[n.elem_idx].name_invalid_utf8
		}
	}
	shrink(&nodes_dyn)
	shrink(&leaves_dyn)

	tree = {
		nodes     = nodes_dyn[:],
		leaves    = leaves_dyn[:],
		root      = root_idx,
		is_flat   = is_flat,
		allocator = allocator,
	}
	return tree, nil
}

@(private, require_results)
parse_schema_subtree :: proc(
	schema: []Schema_Element,
	cursor: ^int,
	parent_def: u32,
	parent_rep: u32,
	top_col: int,
	depth: u64,
	max_depth: u64,
	nodes: ^[dynamic]Schema_Node,
	leaves: ^[dynamic]Leaf_Info,
	allocator: runtime.Allocator,
	suppress_self_repeat := false,
) -> (idx: int, err: tape.Error) {
	if depth > max_depth {
		return 0, tape.Exceeded{at = 0, kind = .Depth}
	}
	if cursor^ >= len(schema) {
		return 0, fault_at(0, .Bad_Schema)
	}
	elem_idx := cursor^
	se := &schema[elem_idx]
	cursor^ += 1

	cur_def := parent_def
	cur_rep := parent_rep
	if se.repetition == .Optional || se.repetition == .Repeated {
		cur_def += 1
	}
	if se.repetition == .Repeated {
		cur_rep += 1
	}

	// Primitive leaf node.
	if se.has_type && !se.has_children {
		if is_decimal_col(se) {
			prec := effective_decimal_precision(se)
			sc := effective_decimal_scale(se)
			if prec <= 0 || prec > 38 || sc < -38 || sc > 38 {
				return 0, fault_at(0, .Bad_Schema)
			}
		}
		leaf_idx := len(leaves^)
		if _, aerr := append(leaves, Leaf_Info{
			elem     = se,
			elem_idx = elem_idx,
			max_def  = cur_def,
			max_rep  = cur_rep,
			top_col  = top_col,
		}); aerr != nil {
			return 0, aerr
		}
		leaf_node_idx := len(nodes^)
		if _, aerr := append(nodes, Schema_Node{
			kind      = .Leaf,
			name      = se.name,
			elem_idx  = elem_idx,
			def_level = cur_def,
			rep_level = cur_rep,
			leaf_lo   = leaf_idx,
			leaf_hi   = leaf_idx + 1,
		}); aerr != nil {
			return 0, aerr
		}
		if se.repetition == .Repeated && !suppress_self_repeat {
			wrap_idx := len(nodes^)
			ch, cerr := make([]int, 1, allocator)
			if cerr != nil { return 0, cerr }
			ch[0] = leaf_node_idx
			if _, aerr := append(nodes, Schema_Node{
				kind      = .Repeated,
				name      = se.name,
				elem_idx  = elem_idx,
				def_level = cur_def,
				rep_level = cur_rep,
				inner_def = cur_def,
				inner_rep = cur_rep,
				leaf_lo   = leaf_idx,
				leaf_hi   = leaf_idx + 1,
				children  = ch,
			}); aerr != nil {
				delete(ch, allocator)
				return 0, aerr
			}
			return wrap_idx, nil
		}
		return leaf_node_idx, nil
	}

	// Group node.
	if !se.has_children || se.num_children < 0 || int(se.num_children) > len(schema) - cursor^ {
		return 0, fault_at(0, .Bad_Schema)
	}
	n_ch := int(se.num_children)
	leaf_lo := len(leaves^)

	// Standard Parquet LIST (3-level or 2-level).
	is_list := (se.logical.kind == .List || se.converted == .List) && (se.repetition != .Repeated || suppress_self_repeat) && n_ch == 1
	if is_list {
		rep_elem_idx := cursor^
		if rep_elem_idx >= len(schema) {
			return 0, fault_at(0, .Bad_Schema)
		}
		rep_se := &schema[rep_elem_idx]
		if rep_se.repetition == .Repeated {
			rep_def := cur_def + 1
			rep_rep := cur_rep + 1
			// Determine 3-level vs 2-level per Apache Parquet LogicalTypes backwards-compatibility rules.
			is_three_level := !rep_se.has_type && rep_se.has_children && rep_se.num_children == 1 &&
				rep_se.name != "array" && !(len(rep_se.name) == len(se.name) + 6 && rep_se.name[:len(se.name)] == se.name && rep_se.name[len(se.name):] == "_tuple")
			elem_node_idx: int
			if is_three_level {
				cursor^ += 1 // consume repeated wrapper `list`
				elem_node_idx = parse_schema_subtree(schema, cursor, rep_def, rep_rep, top_col, depth + 1, max_depth, nodes, leaves, allocator) or_return
			} else {
				// 2-level list: repeated child IS the element (primitive, struct, or nested LIST/MAP).
				elem_node_idx = parse_schema_subtree(schema, cursor, cur_def, cur_rep, top_col, depth + 1, max_depth, nodes, leaves, allocator, true) or_return
			}
			ch, cerr := make([]int, 1, allocator)
			if cerr != nil { return 0, cerr }
			ch[0] = elem_node_idx
			node_idx := len(nodes^)
			if _, aerr := append(nodes, Schema_Node{
				kind      = .List,
				name      = se.name,
				elem_idx  = elem_idx,
				def_level = cur_def,
				rep_level = cur_rep,
				inner_def = rep_def,
				inner_rep = rep_rep,
				leaf_lo   = leaf_lo,
				leaf_hi   = len(leaves^),
				children  = ch,
			}); aerr != nil {
				delete(ch, allocator)
				return 0, aerr
			}
			return node_idx, nil
		}
	}

	// Standard Parquet MAP (`MAP` / `MAP_KEY_VALUE` -> repeated `key_value` group with 2 children: `key`, `value`).
	is_map := (se.logical.kind == .Map || se.converted == .Map || se.converted == .Map_Key_Value) && (se.repetition != .Repeated || suppress_self_repeat) && n_ch == 1
	if is_map {
		kv_idx := cursor^
		if kv_idx < len(schema) {
			kv_se := &schema[kv_idx]
			if !kv_se.has_type && kv_se.has_children && kv_se.repetition == .Repeated && kv_se.num_children == 2 {
				cursor^ += 1 // consume repeated `key_value` group
				kv_def := cur_def + 1
				kv_rep := cur_rep + 1
				key_node_idx := parse_schema_subtree(schema, cursor, kv_def, kv_rep, top_col, depth + 1, max_depth, nodes, leaves, allocator) or_return
				val_node_idx := parse_schema_subtree(schema, cursor, kv_def, kv_rep, top_col, depth + 1, max_depth, nodes, leaves, allocator) or_return
				ch, cerr := make([]int, 2, allocator)
				if cerr != nil { return 0, cerr }
				ch[0] = key_node_idx
				ch[1] = val_node_idx
				knode := &nodes[key_node_idx]
				str_keys := knode.kind == .Leaf && schema_element_is_utf8(&schema[knode.elem_idx])
				node_idx := len(nodes^)
				if _, aerr := append(nodes, Schema_Node{
					kind         = .Map,
					name         = se.name,
					elem_idx     = elem_idx,
					def_level    = cur_def,
					rep_level    = cur_rep,
					inner_def    = kv_def,
					inner_rep    = kv_rep,
					leaf_lo      = leaf_lo,
					leaf_hi      = len(leaves^),
					children     = ch,
					map_str_keys = str_keys,
				}); aerr != nil {
					delete(ch, allocator)
					return 0, aerr
				}
				return node_idx, nil
			}
		}
	}

	// Struct group (optionally wrapped in `.Repeated` if this group itself has `repetition == .Repeated`).
	struct_idx := len(nodes^)
	if _, aerr := append(nodes, Schema_Node{
		kind      = .Struct,
		name      = se.name,
		elem_idx  = elem_idx,
		def_level = cur_def,
		rep_level = cur_rep,
		leaf_lo   = leaf_lo,
	}); aerr != nil {
		return 0, aerr
	}
	ch, cerr := make([]int, n_ch, allocator)
	if cerr != nil { return 0, cerr }
	nodes[struct_idx].children = ch
	for i in 0 ..< n_ch {
		cidx := parse_schema_subtree(schema, cursor, cur_def, cur_rep, top_col, depth + 1, max_depth, nodes, leaves, allocator) or_return
		nodes[struct_idx].children[i] = cidx
	}
	nodes[struct_idx].leaf_hi = len(leaves^)

	if se.repetition == .Repeated && !suppress_self_repeat {
		wrap_idx := len(nodes^)
		wch, wcerr := make([]int, 1, allocator)
		if wcerr != nil { return 0, wcerr }
		wch[0] = struct_idx
		if _, aerr := append(nodes, Schema_Node{
			kind      = .Repeated,
			name      = se.name,
			elem_idx  = elem_idx,
			def_level = cur_def,
			rep_level = cur_rep,
			inner_def = cur_def,
			inner_rep = cur_rep,
			leaf_lo   = leaf_lo,
			leaf_hi   = len(leaves^),
			children  = wch,
		}); aerr != nil {
			delete(wch, allocator)
			return 0, aerr
		}
		return wrap_idx, nil
	}
	return struct_idx, nil
}

// Validates UTF-8 across all Parquet schema element names.
@(private, require_results)
check_schema_utf8 :: proc(elems: []Schema_Element, lax_utf8: bool, tolerated: ^bool) -> tape.Error {
	for &se in elems {
		if len(se.name) > 0 && !kernel.utf8_valid(transmute([]u8)se.name) {
			if !lax_utf8 {
				return fault_at(0, .Invalid_Utf8)
			}
			se.name_invalid_utf8 = true
			if tolerated != nil {
				tolerated^ = true
			}
		}
	}
	return nil
}

@(private, require_results)
elem_key_spelling :: #force_inline proc "contextless" (se: ^Schema_Element) -> u16 {
	return (tape.SPELLING_DECODE | tape.SPELLING_LAX) if se.name_invalid_utf8 else 0
}

@(private, require_results)
schema_node_key_spelling :: #force_inline proc "contextless" (sn: ^Schema_Node) -> u16 {
	return (tape.SPELLING_DECODE | tape.SPELLING_LAX) if sn.name_invalid_utf8 else 0
}

@(private, require_results)
elem_name_equals :: proc "contextless" (se: ^Schema_Element, name: string) -> bool {
	if !se.name_invalid_utf8 {
		return se.name == name
	}
	t := tape.Token{lo = 0, n = u32(len(se.name)), kind = .String, spelling = elem_key_spelling(se)}
	o := tape.Token{lo = 0, n = u32(len(name)), kind = .String}
	return same_text(transmute([]u8)se.name, t, transmute([]u8)name, o)
}

@(private, require_results)
schema_node_name_equals :: proc "contextless" (sn: ^Schema_Node, name: string) -> bool {
	if !sn.name_invalid_utf8 {
		return sn.name == name
	}
	t := tape.Token{lo = 0, n = u32(len(sn.name)), kind = .String, spelling = schema_node_key_spelling(sn)}
	o := tape.Token{lo = 0, n = u32(len(name)), kind = .String}
	return same_text(transmute([]u8)sn.name, t, transmute([]u8)name, o)
}

// Checks for duplicate column names among root's top-level children, nested structs, and non-string-keyed map entries.
@(private, require_results)
tree_has_duplicate_column :: proc "contextless" (tree: ^Schema_Tree) -> bool {
	for &n in tree.nodes {
		if n.kind != .Struct && !(n.kind == .Map && !n.map_str_keys) { continue }
		for i in 0 ..< len(n.children) {
			ni := &tree.nodes[n.children[i]]
			for j in 0 ..< i {
				nj := &tree.nodes[n.children[j]]
				if !ni.name_invalid_utf8 && !nj.name_invalid_utf8 {
					if ni.name == nj.name {
						return true
					}
				} else {
					ti := tape.Token{lo = 0, n = u32(len(ni.name)), kind = .String, spelling = schema_node_key_spelling(ni)}
					tj := tape.Token{lo = 0, n = u32(len(nj.name)), kind = .String, spelling = schema_node_key_spelling(nj)}
					if same_text(transmute([]u8)ni.name, ti, transmute([]u8)nj.name, tj) {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private, require_results)
tree_has_str_map :: proc "contextless" (tree: ^Schema_Tree) -> bool {
	for &n in tree.nodes {
		if n.kind == .Map && n.map_str_keys {
			return true
		}
	}
	return false
}

@(private, require_results)
is_unsigned_column :: proc "contextless" (se: ^Schema_Element) -> bool {
	if se.logical.kind == .Integer {
		return !se.logical.is_signed
	}
	#partial switch se.converted {
	case .Uint_8, .Uint_16, .Uint_32, .Uint_64:
		return true
	}
	return false
}

@(private, require_results)
num_spelling_for :: proc "contextless" (se: ^Schema_Element) -> u16 {
	#partial switch se.phys_type {
	case .Int32:
		return NUM_U32 if is_unsigned_column(se) else NUM_I32
	case .Int64:
		return NUM_U64 if is_unsigned_column(se) else NUM_I64
	case .Float:
		return NUM_F32
	case .Double:
		return NUM_F64
	}
	return NUM_I64
}
