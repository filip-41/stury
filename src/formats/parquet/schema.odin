package parquet

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/stack"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parquet schema tree builder for flat and nested Struct / List (2- and 3-level) / Map / Repeated groups.
// Computes Dremel `max_def` and `max_rep` levels using an explicit heap-backed stack.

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
	// For `.List` / `.Map`: definition & repetition levels of the inner repeated wrapper (`list` / `key_value`).
	inner_def:         u32,
	inner_rep:         u32,
	// Contiguous range `[leaf_lo ..< leaf_hi)` of leaves in `Schema_Tree.leaves` belonging to this subtree.
	leaf_lo:           int,
	leaf_hi:           int,
	// Indices into `Schema_Tree.nodes`:
	// - `.Struct`: struct fields
	// - `.List`:   1 child (element node)
	// - `.Map`:    1 or 2 children (`[0]` = key node, optional `[1]` = value node)
	// - `.Repeated`: 1 child (the inner single element node)
	children:          []int,
	map_str_keys:      bool, // true when `.Map` key is a UTF-8 string leaf
}

@(private)
Leaf_Info :: struct {
	elem:    ^Schema_Element,
	max_def: u32,
	max_rep: u32,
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

@(private = "file", rodata)
FLBA_DECIMAL_MAX_PREC := [33]u8{
	0, 2, 4, 6, 9, 11, 14, 16, 18, 21, 23, 26, 28, 31, 33, 35, 38, 40,
	43, 45, 47, 50, 52, 55, 57, 59, 62, 64, 67, 69, 71, 74, 76,
}

@(private = "file", require_results)
validate_meta_rows :: proc "contextless" (meta: ^File_Meta_Data, n_leaves: int) -> tape.Error {
	if meta.row_groups == nil && meta.rg_count > 0 {
		if meta.rg_meta_invalid || meta.rg_col_count != n_leaves || meta.rg_row_sum != meta.num_rows {
			return fault_at(0, .Bad_Schema)
		}
		return nil
	}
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

@(private = "file")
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
	depth:                 u64,
	suppress_self_repeat:  bool,
	child_suppress_repeat: bool,
}

@(private = "file", require_results)
wrap_repeated :: proc(
	nodes_dyn: ^[dynamic]Schema_Node,
	se: ^Schema_Element,
	elem_idx: int,
	inner_idx: int,
	def_l, rep_l: u32,
	leaf_lo, leaf_hi: int,
	schema_tolerated: bool,
	a: runtime.Allocator,
) -> (wrap_idx: int, err: runtime.Allocator_Error) {
	wch := make([]int, 1, a) or_return
	wch[0] = inner_idx
	wrap_idx = len(nodes_dyn^)
	if _, aerr := append(nodes_dyn, Schema_Node{
		kind              = .Repeated,
		name              = se.name,
		name_invalid_utf8 = schema_elem_invalid_utf8(se.name, schema_tolerated),
		elem_idx          = elem_idx,
		def_level         = def_l,
		inner_def         = def_l,
		inner_rep         = rep_l,
		leaf_lo           = leaf_lo,
		leaf_hi           = leaf_hi,
		children          = wch,
	}); aerr != nil {
		delete(wch, a)
		return 0, aerr
	}
	return wrap_idx, nil
}

@(private = "file", require_results)
open_group_node :: proc(
	nodes_dyn: ^[dynamic]Schema_Node,
	st: ^stack.Small_Stack(Parse_Frame, 16),
	kind: Node_Kind,
	se: ^Schema_Element,
	elem_idx: int,
	parent_node_idx, parent_slot: int,
	n_children: int,
	cur_def, cur_rep, child_def, child_rep, inner_def, inner_rep: u32,
	leaf_lo: int,
	depth: u64,
	suppress_self, child_suppress: bool,
	schema_tolerated: bool,
	a: runtime.Allocator,
) -> runtime.Allocator_Error {
	ch := make([]int, n_children, a) or_return
	node_idx := len(nodes_dyn^)
	if _, aerr := append(nodes_dyn, Schema_Node{
		kind              = kind,
		name              = se.name,
		name_invalid_utf8 = schema_elem_invalid_utf8(se.name, schema_tolerated),
		elem_idx          = elem_idx,
		def_level         = cur_def,
		inner_def         = inner_def,
		inner_rep         = inner_rep,
		leaf_lo           = leaf_lo,
		children          = ch,
	}); aerr != nil {
		delete(ch, a)
		return aerr
	}
	return stack.push_dyn(st, Parse_Frame{
		node_idx              = node_idx,
		elem_idx              = elem_idx,
		parent_node_idx       = parent_node_idx,
		parent_slot           = parent_slot,
		n_children            = n_children,
		child_def             = child_def,
		child_rep             = child_rep,
		cur_def               = cur_def,
		cur_rep               = cur_rep,
		depth                 = depth,
		suppress_self_repeat  = suppress_self,
		child_suppress_repeat = child_suppress,
	}, a, true)
}

@(private, require_results)
build_schema_tree :: proc(
	meta: ^File_Meta_Data,
	max_depth: u64,
	allocator: runtime.Allocator,
	schema_tolerated := false,
	steps: ^u64 = nil,
	max_steps: u64 = 0,
) -> (tree: Schema_Tree, err: tape.Error) {
	schema := meta.schema
	if len(schema) == 0 || !schema[0].has_children || schema[0].num_children < 0 || schema[0].has_type {
		return {}, fault_at(0, .Bad_Schema)
	}
	root_n := int(schema[0].num_children)
	if root_n > len(schema) - 1 {
		return {}, fault_at(0, .Bad_Schema)
	}

	nodes_dyn := make([dynamic]Schema_Node, allocator)
	leaves_dyn := make([dynamic]Leaf_Info, allocator)
	st: stack.Small_Stack(Parse_Frame, 16)
	defer delete(st.dyn)
	defer if err != nil {
		for &n in nodes_dyn { delete(n.children, allocator) }
		delete(nodes_dyn)
		delete(leaves_dyn)
	}

	open_group_node(&nodes_dyn, &st, .Struct, &schema[0], 0, -1, 0, root_n, 0, 0, 0, 0, 0, 0, 0, 0, false, false, schema_tolerated, allocator) or_return

	cursor := 1
	for stack.len(&st) > 0 {
		top := stack.top(&st)
		if top.next_child == top.n_children {
			frame := top^
			stack.pop(&st)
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
					result_idx = wrap_repeated(&nodes_dyn, se, frame.elem_idx, frame.node_idx, frame.cur_def, frame.cur_rep, n.leaf_lo, n.leaf_hi, schema_tolerated, allocator) or_return
				}
				nodes_dyn[frame.parent_node_idx].children[frame.parent_slot] = result_idx
			}
			continue
		}

		slot := top.next_child
		top.next_child += 1
		parent_node_idx := top.node_idx
		parent_def := top.child_def
		parent_rep := top.child_rep
		depth := top.depth + 1
		suppress_self := top.child_suppress_repeat

		if depth > max_depth {
			return {}, tape.Exceeded{at = 0, kind = .Depth}
		}
		if max_steps > 0 && steps != nil {
			tape.step_charge(steps, max_steps, 1, 0) or_return
		}
		if cursor >= len(schema) {
			return {}, fault_at(0, .Bad_Schema)
		}
		elem_idx := cursor
		se := &schema[elem_idx]
		cursor += 1

		if se.has_type && se.has_children {
			return {}, fault_at(0, .Bad_Schema)
		}
		if se.repetition == .None {
			return {}, fault_at(0, .Bad_Schema)
		}
		// MAP key (slot 0 of a .Map node) must be REQUIRED.
		if nodes_dyn[parent_node_idx].kind == .Map && slot == 0 && se.repetition != .Required {
			return {}, fault_at(0, .Bad_Schema)
		}

		cur_def := parent_def
		cur_rep := parent_rep
		if se.repetition == .Optional || se.repetition == .Repeated {
			cur_def += 1
		}
		if se.repetition == .Repeated {
			cur_rep += 1
		}

		// Primitive leaf node.
		if se.has_type {
			if is_decimal_col(se) {
				prec := effective_decimal_precision(se)
				sc := effective_decimal_scale(se)
				if prec <= 0 || prec > 76 || sc < 0 || sc > prec {
					return {}, fault_at(0, .Bad_Schema)
				}
				#partial switch se.phys_type {
				case .Int32:
					if prec > 9 { return {}, fault_at(0, .Bad_Schema) }
				case .Int64:
					if prec > 18 { return {}, fault_at(0, .Bad_Schema) }
				case .Byte_Array:
				case .Fixed_Len_Byte_Array:
					if se.type_length <= 0 || se.type_length > 32 || prec > i32(FLBA_DECIMAL_MAX_PREC[se.type_length]) {
						return {}, fault_at(0, .Bad_Schema)
					}
				case:
					return {}, fault_at(0, .Bad_Schema)
				}
			}
			if se.logical.kind == .Uuid && (se.phys_type != .Fixed_Len_Byte_Array || se.type_length != 16) {
				return {}, fault_at(0, .Bad_Schema)
			}
			leaf_idx := len(leaves_dyn)
			if _, aerr := append(&leaves_dyn, Leaf_Info{elem = se, max_def = cur_def, max_rep = cur_rep}); aerr != nil {
				return {}, aerr
			}
			leaf_node_idx := len(nodes_dyn)
			if _, aerr := append(&nodes_dyn, Schema_Node{
				kind              = .Leaf,
				name              = se.name,
				name_invalid_utf8 = schema_elem_invalid_utf8(se.name, schema_tolerated),
				elem_idx          = elem_idx,
				def_level         = cur_def,
				leaf_lo           = leaf_idx,
				leaf_hi           = leaf_idx + 1,
			}); aerr != nil {
				return {}, aerr
			}
			result_idx := leaf_node_idx
			if se.repetition == .Repeated && !suppress_self {
				result_idx = wrap_repeated(&nodes_dyn, se, elem_idx, leaf_node_idx, cur_def, cur_rep, leaf_idx, leaf_idx + 1, schema_tolerated, allocator) or_return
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
		list_annot := se.logical.kind == .List || se.converted == .List
		map_annot := se.logical.kind == .Map || se.converted == .Map || se.converted == .Map_Key_Value
		if list_annot && map_annot {
			return {}, fault_at(0, .Bad_Schema)
		}

		// Standard Parquet LIST (3-level or 2-level).
		if list_annot && (se.repetition != .Repeated || suppress_self) && n_ch == 1 {
			if cursor >= len(schema) {
				return {}, fault_at(0, .Bad_Schema)
			}
			rep_se := &schema[cursor]
			if rep_se.repetition == .Repeated {
				rep_def := cur_def + 1
				rep_rep := cur_rep + 1
				// Determine 3-level vs 2-level per Apache Parquet LogicalTypes backwards-compatibility rules.
				is_three_level := !rep_se.has_type && rep_se.has_children && rep_se.num_children == 1 &&
					rep_se.name != "array" &&
					!(len(rep_se.name) == len(se.name) + 6 && rep_se.name[:len(se.name)] == se.name && rep_se.name[len(se.name):] == "_tuple") &&
					(cursor + 1 >= len(schema) || schema[cursor + 1].repetition != .Repeated)
				if is_three_level {
					cursor += 1
				}
				c_def := rep_def if is_three_level else cur_def
				c_rep := rep_rep if is_three_level else cur_rep
				open_group_node(&nodes_dyn, &st, .List, se, elem_idx, parent_node_idx, slot, 1, cur_def, cur_rep, c_def, c_rep, rep_def, rep_rep, leaf_lo, depth, suppress_self, !is_three_level, schema_tolerated, allocator) or_return
				continue
			}
		}

		// Standard Parquet MAP (`MAP` / `MAP_KEY_VALUE` -> repeated `key_value` group with 1 or 2 children).
		if map_annot && (se.repetition != .Repeated || suppress_self) && n_ch == 1 && cursor < len(schema) {
			kv_se := &schema[cursor]
			if !kv_se.has_type && kv_se.has_children && kv_se.repetition == .Repeated && (kv_se.num_children == 1 || kv_se.num_children == 2) {
				cursor += 1
				kv_def := cur_def + 1
				kv_rep := cur_rep + 1
				open_group_node(&nodes_dyn, &st, .Map, se, elem_idx, parent_node_idx, slot, int(kv_se.num_children), cur_def, cur_rep, kv_def, kv_rep, kv_def, kv_rep, leaf_lo, depth, suppress_self, false, schema_tolerated, allocator) or_return
				continue
			}
		}

		// Struct group (optionally wrapped in `.Repeated` on frame close if `repetition == .Repeated`).
		open_group_node(&nodes_dyn, &st, .Struct, se, elem_idx, parent_node_idx, slot, n_ch, cur_def, cur_rep, cur_def, cur_rep, 0, 0, leaf_lo, depth, suppress_self, false, schema_tolerated, allocator) or_return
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

@(private, require_results)
check_schema_utf8 :: proc(elems: []Schema_Element, lax_utf8: bool, tolerated: ^bool) -> tape.Error {
	for &se in elems {
		if len(se.name) > 0 && !kernel.utf8_valid(transmute([]u8)se.name) {
			if !lax_utf8 {
				return fault_at(0, .Invalid_Utf8)
			}
			tolerated^ = true
		}
	}
	return nil
}

@(private, require_results)
schema_elem_invalid_utf8 :: #force_inline proc "contextless" (name: string, schema_tolerated: bool) -> bool {
	return schema_tolerated && len(name) > 0 && !kernel.utf8_valid(transmute([]u8)name)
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
	return tape.lax_same_text(transmute([]u8)name, t, transmute([]u8)target, o)
}

// Checks for duplicate column names among root's top-level children, nested structs, and non-string-keyed map entries.
// Uses a zero-alloc nested loop for `<= 16` children and an open-addressed hash table above 16.
@(private, require_results)
tree_has_duplicate_column :: proc(
	tree: ^Schema_Tree,
	seed: u64 = 0,
	allocator := context.allocator,
	budget := tape.Budget{},
) -> (has_dup: bool, err: tape.Error) {
	room: [64]build.Dup_Slot = ---
	spill: [dynamic]build.Dup_Slot
	spill.allocator = allocator
	defer delete(spill)
	for &n in tree.nodes {
		if n.kind != .Struct && !(n.kind == .Map && !n.map_str_keys) { continue }
		nc := len(n.children)
		if nc <= 16 {
			for i in 0 ..< nc {
				ni := &tree.nodes[n.children[i]]
				for j in 0 ..< i {
					nj := &tree.nodes[n.children[j]]
					if !ni.name_invalid_utf8 && !nj.name_invalid_utf8 {
						if ni.name == nj.name { return true, nil }
					} else {
						ti := tape.Token{lo = 0, n = u32(len(ni.name)), kind = .String, spelling = key_spelling_for(ni.name_invalid_utf8)}
						tj := tape.Token{lo = 0, n = u32(len(nj.name)), kind = .String, spelling = key_spelling_for(nj.name_invalid_utf8)}
						if tape.lax_same_text(transmute([]u8)ni.name, ti, transmute([]u8)nj.name, tj) { return true, nil }
					}
				}
			}
			continue
		}
		slots := build.dup_table_init(room[:], &spill, nc, budget.memory) or_return
		mask := u32(len(slots) - 1)
		for i in 0 ..< nc {
			ni := &tree.nodes[n.children[i]]
			ti := tape.Token{lo = 0, n = u32(len(ni.name)), kind = .String, spelling = key_spelling_for(ni.name_invalid_utf8)}
			h := tape.lax_key_hash(transmute([]u8)ni.name, ti, seed)
			pos := int(h & mask)
			for {
				s := &slots[pos]
				if s.ref == 0 {
					s.hash = h
					s.ref = tape.Node_Index(i + 1)
					break
				}
				if s.hash == h {
					nj := &tree.nodes[n.children[int(s.ref) - 1]]
					if !ni.name_invalid_utf8 && !nj.name_invalid_utf8 {
						if ni.name == nj.name { return true, nil }
					} else {
						tj := tape.Token{lo = 0, n = u32(len(nj.name)), kind = .String, spelling = key_spelling_for(nj.name_invalid_utf8)}
						if tape.lax_same_text(transmute([]u8)ni.name, ti, transmute([]u8)nj.name, tj) { return true, nil }
					}
				}
				pos = (pos + 1) & int(mask)
			}
		}
	}
	return false, nil
}

// Opens and validates Parquet footer, schema UTF-8, schema tree, and duplicate-column checks.
@(private, require_results)
open_validated_meta :: proc(
	src: []u8,
	opts: Options,
	max_depth: u64,
	allocator: runtime.Allocator,
	mem_used_out: ^u64 = nil,
	steps_out: ^u64 = nil,
	footer_flags := Footer_Flags{},
) -> (meta: File_Meta_Data, tree: Schema_Tree, schema_tolerated: bool, has_dup: bool, steps: u64, err: tape.Error) {
	steps_p := steps_out if steps_out != nil else &steps
	meta = parse_footer(src, allocator, opts.budget, mem_used_out, steps_p, footer_flags) or_return
	defer if err != nil { destroy_file_meta(&meta) }
	check_schema_utf8(meta.schema, .Invalid_Utf8 in opts.tolerate, &schema_tolerated) or_return
	if mem_used_out != nil {
		tape.charge_meta_mem(mem_used_out, u64(len(meta.schema)) * size_of(Schema_Node), opts.budget, 0) or_return
	}
	tree = build_schema_tree(&meta, max_depth, allocator, schema_tolerated, steps_p, opts.budget.steps) or_return
	defer if err != nil { destroy_schema_tree(&tree) }
	has_dup = tree_has_duplicate_column(&tree, opts.seed, allocator, opts.budget) or_return
	if opts.dups == .Refuse && has_dup {
		err = fault_at(0, .Duplicate_Column)
		return
	}
	return meta, tree, schema_tolerated, has_dup, steps_p^, nil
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
		return tape.BIN_NUM_U32 if is_unsigned_column(se) else tape.BIN_NUM_I32
	case .Int64:
		return tape.BIN_NUM_U64 if is_unsigned_column(se) else tape.BIN_NUM_I64
	case .Float:
		return tape.BIN_NUM_F32
	case .Double:
		return tape.BIN_NUM_F64
	}
	return tape.BIN_NUM_I64
}
