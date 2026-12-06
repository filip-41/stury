package parquet

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Parquet schema tree builder supporting flat tables AND nested Struct / List (2-level & 3-level) /
// Map / Repeated groups with exact Dremel `max_def` and `max_rep` levels and strict depth enforcement.
// Uses an explicit heap-backed stack (zero native recursion).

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
	def_level:         u32, // node's own max definition level (`def >= def_level` => present/non-null)
	rep_level:         u32, // node's own max repetition level
	// For `.List` / `.Map`: definition & repetition levels of the inner repeated wrapper (`list` / `key_value`).
	inner_def:         u32,
	inner_rep:         u32,
	// Contiguous range `[leaf_lo ..< leaf_hi)` of leaves in `Schema_Tree.leaves` belonging to this subtree.
	leaf_lo:           int,
	leaf_hi:           int,
	// Indices into `Schema_Tree.nodes`:
	// - `.Struct`: struct fields
	// - `.List`:   1 child (element node)
	// - `.Map`:    2 children (`[0]` = key node, `[1]` = value node)
	// - `.Repeated`: 1 child (the inner single element node)
	children:          []int,
	map_str_keys:      bool, // true when `.Map` key is a UTF-8 string leaf
}

@(private)
Leaf_Info :: struct {
	elem:     ^Schema_Element,
	elem_idx: int,
	max_def:  u32,
	max_rep:  u32,
	top_col:  int, // index among root's top-level columns
}

@(private)
Schema_Tree :: struct {
	nodes:     []Schema_Node,
	leaves:    []Leaf_Info,
	root:      int,
	is_flat:   bool,
	allocator: runtime.Allocator,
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
@(private = "file", require_results)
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
	schema := meta.schema
	if len(schema) == 0 || !schema[0].has_children || schema[0].num_children < 0 {
		return {}, fault_at(0, .Bad_Schema)
	}
	root_n := int(schema[0].num_children)
	if root_n > len(schema) - 1 {
		return {}, fault_at(0, .Bad_Schema)
	}

	nodes_dyn := make([dynamic]Schema_Node, allocator)
	leaves_dyn := make([dynamic]Leaf_Info, allocator)
	defer if err != nil {
		for &n in nodes_dyn { delete(n.children, allocator) }
		delete(nodes_dyn)
		delete(leaves_dyn)
	}

	Parse_Frame :: struct {
		node_idx:              int,
		elem_idx:              int,
		parent_node_idx:       int,
		parent_slot:           int,
		next_child:            int,
		n_children:            int,
		child_def:             u32,
		child_rep:             u32,
		cur_def:               u32,
		cur_rep:               u32,
		top_col:               int,
		depth:                 u64,
		suppress_self_repeat:  bool,
		child_suppress_repeat: bool,
	}

	small_stack: [16]Parse_Frame = ---
	small_len := 0
	spill_stack := make([dynamic]Parse_Frame, allocator)
	defer delete(spill_stack)

	push_frame :: proc(
		small: ^[16]Parse_Frame,
		slen: ^int,
		spill: ^[dynamic]Parse_Frame,
		f: Parse_Frame,
	) -> runtime.Allocator_Error {
		if len(spill^) == 0 && slen^ < len(small^) {
			small[slen^] = f
			slen^ += 1
			return nil
		}
		if len(spill^) == 0 {
			reserve(spill, slen^ * 2) or_return
			append(spill, ..small[:slen^]) or_return
			slen^ = 0
		}
		append(spill, f) or_return
		return nil
	}

	top_children, cerr := make([]int, root_n, allocator)
	if cerr != nil {
		return {}, cerr
	}
	if _, aerr := append(&nodes_dyn, Schema_Node{
		kind              = .Struct,
		name              = schema[0].name,
		name_invalid_utf8 = schema[0].name_invalid_utf8,
		elem_idx          = 0,
		children          = top_children,
	}); aerr != nil {
		delete(top_children, allocator)
		return {}, aerr
	}
	if aerr := push_frame(&small_stack, &small_len, &spill_stack, Parse_Frame{
		node_idx        = 0,
		elem_idx        = 0,
		parent_node_idx = -1,
		n_children      = root_n,
		depth           = 0,
	}); aerr != nil {
		return {}, aerr
	}

	cursor := 1
	for small_len > 0 || len(spill_stack) > 0 {
		top := &spill_stack[len(spill_stack) - 1] if len(spill_stack) > 0 else &small_stack[small_len - 1]
		if top.next_child == top.n_children {
			// Finish this group frame.
			frame := top^
			if len(spill_stack) > 0 {
				pop(&spill_stack)
			} else {
				small_len -= 1
			}
			n := &nodes_dyn[frame.node_idx]
			n.leaf_hi = len(leaves_dyn)
			if n.kind == .Map {
				knode := &nodes_dyn[n.children[0]]
				n.map_str_keys = knode.kind == .Leaf && schema_element_is_utf8(&schema[knode.elem_idx])
			}
			result_idx := frame.node_idx
			if frame.parent_node_idx >= 0 {
				se := &schema[frame.elem_idx]
				if n.kind == .Struct && se.repetition == .Repeated && !frame.suppress_self_repeat {
					wch, wcerr := make([]int, 1, allocator)
					if wcerr != nil { return {}, wcerr }
					wch[0] = frame.node_idx
					wrap_idx := len(nodes_dyn)
					if _, aerr := append(&nodes_dyn, Schema_Node{
						kind              = .Repeated,
						name              = se.name,
						name_invalid_utf8 = se.name_invalid_utf8,
						elem_idx          = frame.elem_idx,
						def_level         = frame.cur_def,
						rep_level         = frame.cur_rep,
						inner_def         = frame.cur_def,
						inner_rep         = frame.cur_rep,
						leaf_lo           = n.leaf_lo,
						leaf_hi           = n.leaf_hi,
						children          = wch,
					}); aerr != nil {
						delete(wch, allocator)
						return {}, aerr
					}
					result_idx = wrap_idx
				}
				nodes_dyn[frame.parent_node_idx].children[frame.parent_slot] = result_idx
			}
			continue
		}

		// Parse next child of `top`.
		slot := top.next_child
		top.next_child += 1
		parent_node_idx := top.node_idx
		parent_def := top.child_def
		parent_rep := top.child_rep
		top_col := slot if parent_node_idx == 0 else top.top_col
		depth := top.depth + 1
		suppress_self := top.child_suppress_repeat

		if depth > max_depth {
			return {}, tape.Exceeded{at = 0, kind = .Depth}
		}
		if cursor >= len(schema) {
			return {}, fault_at(0, .Bad_Schema)
		}
		elem_idx := cursor
		se := &schema[elem_idx]
		cursor += 1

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
					return {}, fault_at(0, .Bad_Schema)
				}
			}
			leaf_idx := len(leaves_dyn)
			if _, aerr := append(&leaves_dyn, Leaf_Info{
				elem     = se,
				elem_idx = elem_idx,
				max_def  = cur_def,
				max_rep  = cur_rep,
				top_col  = top_col,
			}); aerr != nil {
				return {}, aerr
			}
			leaf_node_idx := len(nodes_dyn)
			if _, aerr := append(&nodes_dyn, Schema_Node{
				kind              = .Leaf,
				name              = se.name,
				name_invalid_utf8 = se.name_invalid_utf8,
				elem_idx          = elem_idx,
				def_level         = cur_def,
				rep_level         = cur_rep,
				leaf_lo           = leaf_idx,
				leaf_hi           = leaf_idx + 1,
			}); aerr != nil {
				return {}, aerr
			}
			result_idx := leaf_node_idx
			if se.repetition == .Repeated && !suppress_self {
				ch, ch_err := make([]int, 1, allocator)
				if ch_err != nil { return {}, ch_err }
				ch[0] = leaf_node_idx
				wrap_idx := len(nodes_dyn)
				if _, aerr := append(&nodes_dyn, Schema_Node{
					kind              = .Repeated,
					name              = se.name,
					name_invalid_utf8 = se.name_invalid_utf8,
					elem_idx          = elem_idx,
					def_level         = cur_def,
					rep_level         = cur_rep,
					inner_def         = cur_def,
					inner_rep         = cur_rep,
					leaf_lo           = leaf_idx,
					leaf_hi           = leaf_idx + 1,
					children          = ch,
				}); aerr != nil {
					delete(ch, allocator)
					return {}, aerr
				}
				result_idx = wrap_idx
			}
			nodes_dyn[parent_node_idx].children[slot] = result_idx
			continue
		}

		// Group node.
		if !se.has_children || se.num_children < 0 || int(se.num_children) > len(schema) - cursor {
			return {}, fault_at(0, .Bad_Schema)
		}
		n_ch := int(se.num_children)
		leaf_lo := len(leaves_dyn)

		// Standard Parquet LIST (3-level or 2-level).
		is_list := (se.logical.kind == .List || se.converted == .List) && (se.repetition != .Repeated || suppress_self) && n_ch == 1
		if is_list {
			if cursor >= len(schema) {
				return {}, fault_at(0, .Bad_Schema)
			}
			rep_se := &schema[cursor]
			if rep_se.repetition == .Repeated {
				rep_def := cur_def + 1
				rep_rep := cur_rep + 1
				// Determine 3-level vs 2-level per Apache Parquet LogicalTypes backwards-compatibility rules.
				is_three_level := !rep_se.has_type && rep_se.has_children && rep_se.num_children == 1 &&
					rep_se.name != "array" && !(len(rep_se.name) == len(se.name) + 6 && rep_se.name[:len(se.name)] == se.name && rep_se.name[len(se.name):] == "_tuple")
				if is_three_level {
					cursor += 1 // consume repeated wrapper `list`
				}
				ch, ch_err := make([]int, 1, allocator)
				if ch_err != nil { return {}, ch_err }
				node_idx := len(nodes_dyn)
				if _, aerr := append(&nodes_dyn, Schema_Node{
					kind              = .List,
					name              = se.name,
					name_invalid_utf8 = se.name_invalid_utf8,
					elem_idx          = elem_idx,
					def_level         = cur_def,
					rep_level         = cur_rep,
					inner_def         = rep_def,
					inner_rep         = rep_rep,
					leaf_lo           = leaf_lo,
					children          = ch,
				}); aerr != nil {
					delete(ch, allocator)
					return {}, aerr
				}
				if aerr := push_frame(&small_stack, &small_len, &spill_stack, Parse_Frame{
					node_idx              = node_idx,
					elem_idx              = elem_idx,
					parent_node_idx       = parent_node_idx,
					parent_slot           = slot,
					n_children            = 1,
					child_def             = rep_def if is_three_level else cur_def,
					child_rep             = rep_rep if is_three_level else cur_rep,
					cur_def               = cur_def,
					cur_rep               = cur_rep,
					top_col               = top_col,
					depth                 = depth,
					suppress_self_repeat  = suppress_self,
					child_suppress_repeat = !is_three_level,
				}); aerr != nil {
					return {}, aerr
				}
				continue
			}
		}

		// Standard Parquet MAP (`MAP` / `MAP_KEY_VALUE` -> repeated `key_value` group with 2 children: `key`, `value`).
		is_map := (se.logical.kind == .Map || se.converted == .Map || se.converted == .Map_Key_Value) && (se.repetition != .Repeated || suppress_self) && n_ch == 1
		if is_map && cursor < len(schema) {
			kv_se := &schema[cursor]
			if !kv_se.has_type && kv_se.has_children && kv_se.repetition == .Repeated && kv_se.num_children == 2 {
				cursor += 1 // consume repeated `key_value` group
				kv_def := cur_def + 1
				kv_rep := cur_rep + 1
				ch, ch_err := make([]int, 2, allocator)
				if ch_err != nil { return {}, ch_err }
				node_idx := len(nodes_dyn)
				if _, aerr := append(&nodes_dyn, Schema_Node{
					kind              = .Map,
					name              = se.name,
					name_invalid_utf8 = se.name_invalid_utf8,
					elem_idx          = elem_idx,
					def_level         = cur_def,
					rep_level         = cur_rep,
					inner_def         = kv_def,
					inner_rep         = kv_rep,
					leaf_lo           = leaf_lo,
					children          = ch,
				}); aerr != nil {
					delete(ch, allocator)
					return {}, aerr
				}
				if aerr := push_frame(&small_stack, &small_len, &spill_stack, Parse_Frame{
					node_idx             = node_idx,
					elem_idx             = elem_idx,
					parent_node_idx      = parent_node_idx,
					parent_slot          = slot,
					n_children           = 2,
					child_def            = kv_def,
					child_rep            = kv_rep,
					cur_def              = cur_def,
					cur_rep              = cur_rep,
					top_col              = top_col,
					depth                = depth,
					suppress_self_repeat = suppress_self,
				}); aerr != nil {
					return {}, aerr
				}
				continue
			}
		}

		// Struct group (optionally wrapped in `.Repeated` on frame close if `repetition == .Repeated`).
		ch, ch_err := make([]int, n_ch, allocator)
		if ch_err != nil { return {}, ch_err }
		struct_idx := len(nodes_dyn)
		if _, aerr := append(&nodes_dyn, Schema_Node{
			kind              = .Struct,
			name              = se.name,
			name_invalid_utf8 = se.name_invalid_utf8,
			elem_idx          = elem_idx,
			def_level         = cur_def,
			rep_level         = cur_rep,
			leaf_lo           = leaf_lo,
			children          = ch,
		}); aerr != nil {
			delete(ch, allocator)
			return {}, aerr
		}
		if aerr := push_frame(&small_stack, &small_len, &spill_stack, Parse_Frame{
			node_idx             = struct_idx,
			elem_idx             = elem_idx,
			parent_node_idx      = parent_node_idx,
			parent_slot          = slot,
			n_children           = n_ch,
			child_def            = cur_def,
			child_rep            = cur_rep,
			cur_def              = cur_def,
			cur_rep              = cur_rep,
			top_col              = top_col,
			depth                = depth,
			suppress_self_repeat = suppress_self,
		}); aerr != nil {
			return {}, aerr
		}
	}

	if cursor != len(schema) {
		return {}, fault_at(0, .Bad_Schema)
	}

	is_flat := true
	for cidx in nodes_dyn[0].children {
		cn := &nodes_dyn[cidx]
		if cn.kind != .Leaf || schema[cn.elem_idx].repetition == .Repeated {
			is_flat = false
			break
		}
	}

	validate_meta_rows(meta, len(leaves_dyn)) or_return

	shrink(&nodes_dyn)
	shrink(&leaves_dyn)

	tree = {
		nodes     = nodes_dyn[:],
		leaves    = leaves_dyn[:],
		root      = 0,
		is_flat   = is_flat,
		allocator = allocator,
	}
	return tree, nil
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
key_spelling_for :: #force_inline proc "contextless" (invalid_utf8: bool) -> u16 {
	return (tape.SPELLING_DECODE | tape.SPELLING_LAX) if invalid_utf8 else 0
}

@(private, require_results)
name_equals :: proc "contextless" (name: string, invalid_utf8: bool, target: string) -> bool {
	if !invalid_utf8 {
		return name == target
	}
	t := tape.Token{lo = 0, n = u32(len(name)), kind = .String, spelling = key_spelling_for(true)}
	o := tape.Token{lo = 0, n = u32(len(target)), kind = .String}
	return same_text(transmute([]u8)name, t, transmute([]u8)target, o)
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
					ti := tape.Token{lo = 0, n = u32(len(ni.name)), kind = .String, spelling = key_spelling_for(ni.name_invalid_utf8)}
					tj := tape.Token{lo = 0, n = u32(len(nj.name)), kind = .String, spelling = key_spelling_for(nj.name_invalid_utf8)}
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
