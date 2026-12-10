package parquet

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Nested Parquet schema inference (Struct / 3-level List), explicit schema validation (Struct / List / Map),
// iterative Dremel definition/repetition level shredding, and serial + parallel nested RowGroup writing.

@(private = "file")
Inferred_Kind :: enum u8 {
	Null,
	Boolean,
	Int64,
	Double,
	Utf8,
	Binary,
	List,
	Struct,
}

@(private = "file")
Inferred_Node :: struct {
	name:           string,
	kind:           Inferred_Kind,
	unsigned:       bool,
	has_neg_int:    bool,
	nullable:       bool,
	seen:           bool,
	date_kind:      tape.Date_Kind,
	time_utc:       bool,
	non_null_count: int,
	occ_count:      int,
	last_visit:     u64,
	first_at:       tape.Node_Index,
	elem:           ^Inferred_Node,
	next_free:      ^Inferred_Node, // intrusive LIFO link used only by `destroy_inferred_node`
	children:       [dynamic]^Inferred_Node,
	child_map:      map[string]int, // lazily built when `len(children) > 16`
}

// Iterative intrusive-stack tree destruction (zero recursion, zero allocation).
@(private = "file")
destroy_inferred_node :: proc(root: ^Inferred_Node, a: runtime.Allocator) {
	head := root
	for head != nil {
		n := head
		head = n.next_free
		if n.elem != nil {
			n.elem.next_free = head
			head = n.elem
		}
		for c in n.children {
			if c != nil {
				c.next_free = head
				head = c
			}
		}
		delete(n.name, a)
		delete(n.children)
		delete(n.child_map)
		free(n, a)
	}
}

@(private = "file", require_results)
alloc_inferred_node :: proc(name: string, nullable: bool, a: runtime.Allocator) -> (^Inferred_Node, runtime.Allocator_Error) {
	nf, aerr := new(Inferred_Node, a)
	if aerr != nil || nf == nil {
		return nil, aerr if aerr != nil else .Out_Of_Memory
	}
	if len(name) > 0 {
		cl, cerr := strings.clone(name, a)
		if cerr != nil {
			free(nf, a)
			return nil, cerr
		}
		nf.name = cl
	}
	nf.nullable = nullable
	nf.children.allocator = a
	nf.child_map.allocator = a
	return nf, nil
}

@(private = "file", require_results)
infer_nested_merge_number :: #force_inline proc(
	at: tape.Node_Index,
	nk: spell.Number_Kind,
	is_neg: bool,
	dst: ^Inferred_Node,
) -> Write_Error {
	#partial switch nk {
	case .Int:
		if is_neg { dst.has_neg_int = true }
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.unsigned, dst.seen = .Int64, false, true
		} else if dst.kind == .Int64 && dst.unsigned {
			if is_neg {
				dst.kind, dst.unsigned = .Double, false
			}
		} else if dst.kind != .Int64 && dst.kind != .Double {
			return ops_write.Refused{at, .No_Spelling}
		}
	case .Uint:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.unsigned, dst.seen = .Int64, true, true
		} else if dst.kind == .Int64 && !dst.unsigned {
			if dst.has_neg_int {
				dst.kind, dst.unsigned = .Double, false
			} else {
				dst.unsigned = true
			}
		} else if dst.kind != .Int64 && dst.kind != .Double {
			return ops_write.Refused{at, .No_Spelling}
		}
	case .Float:
		if !dst.seen || dst.kind == .Null || dst.kind == .Int64 {
			dst.kind, dst.unsigned, dst.seen = .Double, false, true
		} else if dst.kind != .Double {
			return ops_write.Refused{at, .No_Spelling}
		}
	case .Wide:
		return ops_write.Refused{at, .No_Spelling}
	}
	return nil
}

@(private = "file")
Infer_Frame :: struct {
	dst:       ^Inferred_Node,
	iter:      tape.Children,
	is_obj:    bool,
	cur_visit: u64,
	hint:      int,
	depth:     u64,
}

@(private = "file", require_results)
infer_push_value :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	at: tape.Node_Index,
	dst: ^Inferred_Node,
	fast_text_num: bool,
	visit_seq: ^u64,
	stack: ^[dynamic]Infer_Frame,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
	depth: u64,
) -> Write_Error {
	if depth > u64(tape.DEFAULT_DEPTH) {
		return ops_write.Refused{at, .Malformed}
	}
	t := doc.nodes[at]
	#partial switch t.kind {
	case .Null:
		dst.nullable = true
		return nil
	case .True, .False:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .Boolean, true
		} else if dst.kind != .Boolean {
			return ops_write.Refused{at, .No_Spelling}
		}
		return nil
	case .Number:
		if fast_text_num {
			if nk, is_neg, ok := classify_short_text_number(doc.src, t); ok {
				return infer_nested_merge_number(at, nk, is_neg, dst)
			}
		}
		num, ok := tape.node_number(doc, at)
		if !ok || num.kind == .Wide {
			return ops_write.Refused{at, .No_Spelling}
		}
		return infer_nested_merge_number(at, num.kind, num.kind == .Int && i64(num.bits) < 0, dst)
	case .String, .Plain:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .Utf8, true
			if .Dates in doc.flags {
				if dk, tu, dok := infer_node_date_kind(doc, at, text_scratch); dok {
					dst.date_kind = dk
					dst.time_utc = tu
				}
			}
		} else if dst.kind != .Utf8 {
			return ops_write.Refused{at, .No_Spelling}
		} else if dst.date_kind != .None && .Dates in doc.flags {
			dk, tu, dok := infer_node_date_kind(doc, at, text_scratch)
			if !dok || dk != dst.date_kind || (dk == .Local_Time && tu != dst.time_utc) {
				dst.date_kind = .None
				dst.time_utc = false
			}
		}
		return nil
	case .Bytes:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .Binary, true
		} else if dst.kind != .Binary {
			return ops_write.Refused{at, .No_Spelling}
		}
		return nil
	case .Array:
		// Each inferred JSON array materializes two Parquet schema groups (`<name>` + `list`) plus its `element`.
		if depth + 2 > u64(tape.DEFAULT_DEPTH) {
			return ops_write.Refused{at, .Malformed}
		}
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen = .List, true
			if dst.elem == nil {
				ef, aerr := alloc_inferred_node("element", false, a)
				if aerr != nil { return aerr }
				dst.elem = ef
			}
		} else if dst.kind != .List {
			return ops_write.Refused{at, .No_Spelling}
		}
		if t.spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{at, .Partial}
		}
		c, p, cerr := tape.children(r, at, a)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{at, .Partial} }
		if _, aerr := append(stack, Infer_Frame{
			dst    = dst.elem,
			iter   = c,
			is_obj = false,
			depth  = depth + 2,
		}); aerr != nil {
			tape.destroy_children(&c)
			return aerr
		}
		return nil
	case .Object:
		if !dst.seen || dst.kind == .Null {
			dst.kind, dst.seen, dst.first_at = .Struct, true, at
		} else if dst.kind != .Struct {
			return ops_write.Refused{at, .No_Spelling}
		}
		if t.spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{at, .Partial}
		}
		c, p, cerr := tape.children(r, at, a)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{at, .Partial} }
		visit_seq^ += 1
		dst.non_null_count += 1
		if _, aerr := append(stack, Infer_Frame{
			dst       = dst,
			iter      = c,
			is_obj    = true,
			cur_visit = visit_seq^,
			hint      = 0,
			depth     = depth + 1,
		}); aerr != nil {
			tape.destroy_children(&c)
			return aerr
		}
		return nil
	}
	return ops_write.Refused{at, .No_Spelling}
}

@(private = "file", require_results)
infer_lookup_or_add_child :: proc(
	dst: ^Inferred_Node,
	kname: string,
	hint: ^int,
	a: runtime.Allocator,
) -> (child: ^Inferred_Node, err: runtime.Allocator_Error) {
	if hint^ < len(dst.children) && dst.children[hint^].name == kname {
		child = dst.children[hint^]
		hint^ += 1
		return child, nil
	}
	if len(dst.child_map) > 0 {
		if j, ok := dst.child_map[kname]; ok {
			hint^ = j + 1
			return dst.children[j], nil
		}
	} else {
		for existing, j in dst.children {
			if existing.name == kname {
				hint^ = j + 1
				return existing, nil
			}
		}
	}
	nf := alloc_inferred_node(kname, false, a) or_return
	if _, perr := append(&dst.children, nf); perr != nil {
		destroy_inferred_node(nf, a)
		return nil, perr
	}
	new_idx := len(dst.children) - 1
	if len(dst.child_map) > 0 {
		reserve(&dst.child_map, len(dst.child_map) + 1) or_return
		dst.child_map[nf.name] = new_idx
	} else if len(dst.children) > 16 {
		reserve(&dst.child_map, len(dst.children)) or_return
		for c, j in dst.children {
			dst.child_map[c.name] = j
		}
	}
	hint^ = len(dst.children)
	return nf, nil
}

@(private = "file", require_results)
finalize_inferred_nullability :: proc(root: ^Inferred_Node, work: ^[dynamic]^Inferred_Node) -> runtime.Allocator_Error {
	clear(work)
	append(work, root) or_return
	for len(work^) > 0 {
		n := pop(work)
		if n.kind == .Struct {
			for c in n.children {
				if c.occ_count < n.non_null_count {
					c.nullable = true
				}
				append(work, c) or_return
			}
		} else if n.kind == .List && n.elem != nil {
			append(work, n.elem) or_return
		}
	}
	return nil
}

@(private = "file", require_results)
sort_inferred_nodes :: proc(root: ^Inferred_Node, work: ^[dynamic]^Inferred_Node) -> runtime.Allocator_Error {
	clear(work)
	append(work, root) or_return
	for len(work^) > 0 {
		n := pop(work)
		if len(n.children) > 1 {
			slice.sort_by(n.children[:], proc(a, b: ^Inferred_Node) -> bool { return a.name < b.name })
		}
		for c in n.children {
			append(work, c) or_return
		}
		if n.elem != nil {
			append(work, n.elem) or_return
		}
	}
	return nil
}

@(private = "file", require_results)
materialize_inferred_children :: proc(
	root: ^Inferred_Node,
	out: ^[dynamic]Schema_Element,
	work: ^[dynamic]^Inferred_Node,
	a: runtime.Allocator,
) -> Write_Error {
	clear(work)
	for i := len(root.children) - 1; i >= 0; i -= 1 {
		append(work, root.children[i]) or_return
	}
	for len(work^) > 0 {
		n := pop(work)
		name_cp: string
		if len(n.name) > 0 {
			name_cp = strings.clone(n.name, a) or_return
		}
		rep := Repetition_Type.Optional if (n.nullable || !n.seen || n.kind == .Null) else .Required

		if !n.seen || n.kind == .Null {
			if _, err := append(out, Schema_Element{
				name       = name_cp,
				has_type   = true,
				phys_type  = .Int32,
				repetition = .Optional,
				converted  = .None,
			}); err != nil {
				delete(name_cp, a)
				return err
			}
			continue
		}

		#partial switch n.kind {
		case .Boolean:
			if _, err := append(out, Schema_Element{
				name       = name_cp,
				has_type   = true,
				phys_type  = .Boolean,
				repetition = rep,
				converted  = .None,
			}); err != nil {
				delete(name_cp, a)
				return err
			}
		case .Int64:
			se := Schema_Element{
				name       = name_cp,
				has_type   = true,
				phys_type  = .Int64,
				repetition = rep,
				converted  = .None,
			}
			if n.unsigned {
				se.converted = .Uint_64
				se.logical = {kind = .Integer, bit_width = 64, is_signed = false}
			}
			if _, err := append(out, se); err != nil {
				delete(name_cp, a)
				return err
			}
		case .Double:
			if _, err := append(out, Schema_Element{
				name       = name_cp,
				has_type   = true,
				phys_type  = .Double,
				repetition = rep,
				converted  = .None,
			}); err != nil {
				delete(name_cp, a)
				return err
			}
		case .Utf8:
			se := Schema_Element{
				name       = name_cp,
				has_type   = true,
				phys_type  = .Byte_Array,
				repetition = rep,
				converted  = .Utf8,
				logical    = {kind = .String},
			}
			if n.date_kind != .None {
				apply_date_kind_to_schema_element(&se, n.date_kind, n.time_utc)
			}
			if _, err := append(out, se); err != nil {
				delete(name_cp, a)
				return err
			}
		case .Binary:
			if _, err := append(out, Schema_Element{
				name       = name_cp,
				has_type   = true,
				phys_type  = .Byte_Array,
				repetition = rep,
				converted  = .None,
			}); err != nil {
				delete(name_cp, a)
				return err
			}
		case .List:
			if _, err := append(out, Schema_Element{
				name         = name_cp,
				repetition   = rep,
				converted    = .List,
				logical      = {kind = .List},
				num_children = 1,
				has_children = true,
			}); err != nil {
				delete(name_cp, a)
				return err
			}
			lname := strings.clone("list", a) or_return
			if _, err := append(out, Schema_Element{
				name         = lname,
				repetition   = .Repeated,
				converted    = .None,
				num_children = 1,
				has_children = true,
			}); err != nil {
				delete(lname, a)
				return err
			}
			append(work, n.elem) or_return
		case .Struct:
			if len(n.children) == 0 || len(n.children) > int(max(i32)) {
				delete(name_cp, a)
				return ops_write.Refused{n.first_at, .No_Spelling}
			}
			if _, err := append(out, Schema_Element{
				name         = name_cp,
				repetition   = rep,
				converted    = .None,
				num_children = i32(len(n.children)),
				has_children = true,
			}); err != nil {
				delete(name_cp, a)
				return err
			}
			for i := len(n.children) - 1; i >= 0; i -= 1 {
				append(work, n.children[i]) or_return
			}
		}
	}
	return nil
}

@(private, require_results)
infer_nested_parquet_schema :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	sort_keys: bool,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (schema: []Schema_Element, err: Write_Error) {
	fast_text_num := .Held not_in doc.flags && tape.is_standard_decimal_format(doc.format)
	root, rerr := alloc_inferred_node("schema", false, a)
	if rerr != nil { return nil, rerr }
	root.kind = .Struct
	root.seen = true
	defer destroy_inferred_node(root, a)

	infer_stack := make([dynamic]Infer_Frame, 0, 16, a) or_return
	defer {
		for &fr in infer_stack {
			tape.destroy_children(&fr.iter)
		}
		delete(infer_stack)
	}

	r := tape.Reader{doc = doc}
	visit_seq := u64(0)
	for row_at in rows {
		if doc.nodes[row_at].kind != .Object {
			return nil, ops_write.Refused{row_at, .Not_A_Table}
		}
		infer_push_value(doc, r, row_at, root, fast_text_num, &visit_seq, &infer_stack, key_scratch, a, 0) or_return
		for len(infer_stack) > 0 {
			top := &infer_stack[len(infer_stack) - 1]
			key, val, cp := tape.next_child(r, &top.iter)
			if cp == .Missing {
				tape.destroy_children(&top.iter)
				pop(&infer_stack)
				continue
			}
			if cp != .Found {
				return nil, ops_write.Refused{row_at, .Partial}
			}
			depth := top.depth
			if top.is_obj {
				kname := read_key_into(doc, r, top.iter, key, key_scratch) or_return
				child := infer_lookup_or_add_child(top.dst, kname, &top.hint, a) or_return
				if child.last_visit != top.cur_visit {
					child.last_visit = top.cur_visit
					child.occ_count += 1
				}
				infer_push_value(doc, r, val, child, fast_text_num, &visit_seq, &infer_stack, key_scratch, a, depth) or_return
			} else {
				elem_dst := top.dst
				infer_push_value(doc, r, val, elem_dst, fast_text_num, &visit_seq, &infer_stack, key_scratch, a, depth) or_return
			}
		}
	}

	work := make([dynamic]^Inferred_Node, 0, 16, a) or_return
	defer delete(work)

	finalize_inferred_nullability(root, &work) or_return
	if sort_keys && len(root.children) > 0 {
		sort_inferred_nodes(root, &work) or_return
	}
	if len(root.children) > int(max(i32)) {
		return nil, ops_write.Refused{0, .No_Spelling}
	}

	list := make([dynamic]Schema_Element, 0, len(root.children) + 8, a) or_return
	defer if err != nil {
		for se in list { delete(se.name, a) }
		delete(list)
	}

	rname := strings.clone("schema", a) or_return
	if _, aerr := append(&list, Schema_Element{
		name         = rname,
		repetition   = .None,
		converted    = .None,
		num_children = i32(len(root.children)),
		has_children = true,
	}); aerr != nil {
		delete(rname, a)
		return nil, aerr
	}
	materialize_inferred_children(root, &list, &work, a) or_return
	shrink(&list)
	return list[:], nil
}

// Validates a caller-supplied Parquet schema and builds its `Schema_Tree` for writing.
@(private, require_results)
validate_write_schema :: proc(schema: []Schema_Element, a: runtime.Allocator) -> (tree: Schema_Tree, err: Write_Error) {
	if len(schema) == 0 {
		return {}, tape.Bad_Option{"schema"}
	}
	for se in schema[1:] {
		if se.repetition == .None || (se.has_type && se.has_children) {
			return {}, tape.Bad_Option{"schema"}
		}
	}
	meta := File_Meta_Data{schema = schema}
	t, terr := build_schema_tree(&meta, tape.DEFAULT_DEPTH, a)
	if terr != nil {
		if aerr, is_oom := terr.(runtime.Allocator_Error); is_oom {
			return {}, aerr
		}
		return {}, tape.Bad_Option{"schema"}
	}
	defer if err != nil { destroy_schema_tree(&t) }
	if tree_has_duplicate_column(&t) || len(t.leaves) == 0 {
		return {}, tape.Bad_Option{"schema"}
	}
	for &n, idx in t.nodes {
		if idx != t.root && n.leaf_lo == n.leaf_hi {
			return {}, tape.Bad_Option{"schema"}
		}
		if n.kind == .Map {
			knode := &t.nodes[n.children[0]]
			if schema[knode.elem_idx].repetition != .Required {
				return {}, tape.Bad_Option{"schema"}
			}
		}
	}
	for lf in t.leaves {
		se := lf.elem
		#partial switch se.phys_type {
		case .Boolean, .Int32, .Int64, .Float, .Double, .Byte_Array:
		case .Fixed_Len_Byte_Array:
			if se.type_length <= 0 {
				return {}, tape.Bad_Option{"schema"}
			}
		case:
			return {}, tape.Bad_Option{"schema"}
		}
	}
	return t, nil
}

// Computes the `path_in_schema` (`[]string`) for every leaf in pre-order (matching `tree.leaves`).
// Callers on untrusted footers must have validated `schema` via `build_schema_tree` and pass `budget` + `mem_used`.
@(private, require_results)
build_leaf_paths :: proc(
	schema: []Schema_Element,
	n_leaves: int,
	a: runtime.Allocator,
	budget := tape.Budget{},
	mem_used: ^u64 = nil,
) -> (paths: [][]string, err: tape.Error) {
	if mem_used != nil {
		charge_thrift_mem(mem_used, u64(n_leaves) * size_of([]string), budget, 0) or_return
	}
	paths = make([][]string, n_leaves, a) or_return
	defer if err != nil {
		for p in paths { delete(p, a) }
		delete(paths, a)
	}
	if n_leaves == 0 || len(schema) == 0 {
		return paths, nil
	}

	Frame :: struct {
		rem: int,
	}
	stack := make([dynamic]Frame, 0, 16, a) or_return
	defer delete(stack)
	cur_path := make([dynamic]string, 0, 16, a) or_return
	defer delete(cur_path)

	append(&stack, Frame{rem = int(schema[0].num_children)}) or_return
	li := 0
	for idx in 1 ..< len(schema) {
		for len(stack) > 0 && stack[len(stack) - 1].rem == 0 {
			pop(&stack)
			if len(cur_path) > 0 {
				pop(&cur_path)
			}
		}
		if len(stack) == 0 {
			break
		}
		stack[len(stack) - 1].rem -= 1
		se := &schema[idx]
		if se.has_type && !se.has_children {
			if li < n_leaves {
				plen := len(cur_path) + 1
				if mem_used != nil {
					charge_thrift_mem(mem_used, u64(plen) * size_of(string), budget, 0) or_return
				}
				p := make([]string, plen, a) or_return
				copy(p, cur_path[:])
				p[len(cur_path)] = se.name
				paths[li] = p
				li += 1
			}
		} else {
			append(&cur_path, se.name) or_return
			append(&stack, Frame{rem = int(se.num_children)}) or_return
		}
	}
	return paths, nil
}

@(private = "file")
Leaf_Buf :: struct {
	defs:       [dynamic]u32,
	reps:       [dynamic]u32,
	vals:       [dynamic]tape.Node_Index,
	num_values: int,
	null_count: i64,
}

@(private = "file")
destroy_leaf_bufs :: proc(bufs: []Leaf_Buf, a: runtime.Allocator) {
	for &lb in bufs {
		delete(lb.defs)
		delete(lb.reps)
		delete(lb.vals)
	}
	delete(bufs, a)
}

@(private = "file", require_results)
shred_null_subtree :: proc(
	tree: ^Schema_Tree,
	sn: ^Schema_Node,
	rep_level: u32,
	def_level: u32,
	leaf_bufs: []Leaf_Buf,
) -> runtime.Allocator_Error {
	for li in sn.leaf_lo ..< sn.leaf_hi {
		lf := &tree.leaves[li]
		lb := &leaf_bufs[li]
		lb.num_values += 1
		lb.null_count += 1
		if lf.max_def > 0 {
			append(&lb.defs, def_level) or_return
		}
		if lf.max_rep > 0 {
			append(&lb.reps, rep_level) or_return
		}
	}
	return nil
}

@(private = "file")
Struct_Field_Map :: struct {
	slots: map[string]int, // populated only for `.Struct` nodes with `len(children) > 16`
}

@(private = "file", require_results)
build_struct_field_maps :: proc(tree: ^Schema_Tree, a: runtime.Allocator) -> (maps: []Struct_Field_Map, err: runtime.Allocator_Error) {
	need := false
	for &n in tree.nodes {
		if n.kind == .Struct && len(n.children) > 16 {
			need = true
			break
		}
	}
	if !need {
		return nil, nil
	}
	maps = make([]Struct_Field_Map, len(tree.nodes), a) or_return
	defer if err != nil {
		destroy_struct_field_maps(maps, a)
	}
	for &n, idx in tree.nodes {
		if n.kind != .Struct || len(n.children) <= 16 {
			continue
		}
		m := make(map[string]int, len(n.children), a) or_return
		maps[idx].slots = m
		for cidx, j in n.children {
			maps[idx].slots[tree.nodes[cidx].name] = j
		}
	}
	return maps, nil
}

@(private = "file")
destroy_struct_field_maps :: proc(maps: []Struct_Field_Map, a: runtime.Allocator) {
	for &m in maps {
		delete(m.slots)
	}
	delete(maps, a)
}

@(private = "file")
destroy_written_row_group :: proc(rg: ^Row_Group, a: runtime.Allocator) {
	for cc in rg.columns {
		delete(cc.meta_data.statistics.min_value, a)
		delete(cc.meta_data.statistics.max_value, a)
	}
	delete(rg.columns, a)
	rg.columns = nil
}

@(private = "file")
Shred_Frame_Kind :: enum u8 {
	Struct,
	List,
	Map_Obj,
	Map_Arr,
}

@(private = "file")
Shred_Frame :: struct {
	kind:            Shred_Frame_Kind,
	node_idx:        int,
	val_idx:         tape.Node_Index,
	rep_level:       u32,
	parent_def:      u32,
	// Struct state:
	val_base:        int,
	val_len:         int,
	next_child:      int,
	// List / Map state:
	iter:            tape.Children,
	count:           int,
	has_pending_val: bool,
	pending_val:     tape.Node_Index,
	pending_rep:     u32,
}

@(private = "file")
Shred_Scratch :: struct {
	stack:    [dynamic]Shred_Frame,
	val_pool: [dynamic]tape.Node_Index,
}

@(private = "file")
shred_scratch_init :: proc(s: ^Shred_Scratch, a: runtime.Allocator) {
	s^ = {}
	s.stack.allocator = a
	s.val_pool.allocator = a
}

@(private = "file")
shred_scratch_destroy :: proc(s: ^Shred_Scratch) {
	for &fr in s.stack {
		if fr.kind != .Struct {
			tape.destroy_children(&fr.iter)
		}
	}
	delete(s.stack)
	delete(s.val_pool)
	s^ = {}
}

@(private = "file", require_results)
collect_struct_fields :: proc(
	tree: ^Schema_Tree,
	field_maps: []Struct_Field_Map,
	node_idx: int,
	doc: ^tape.Document,
	r: tape.Reader,
	val_idx: tape.Node_Index,
	dst_vals: []tape.Node_Index,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error {
	sn := &tree.nodes[node_idx]
	nch := len(sn.children)
	for j in 0 ..< nch {
		dst_vals[j] = tape.NO_NODE
	}
	c, p, cerr := tape.children(r, val_idx, a)
	if cerr != nil { return cerr }
	if p != .Found { return ops_write.Refused{val_idx, .Partial} }
	defer tape.destroy_children(&c)

	has_map := len(field_maps) > 0 && len(field_maps[node_idx].slots) > 0
	hint := 0
	for {
		key, val, cp := tape.next_child(r, &c)
		if cp == .Missing { break }
		if cp != .Found { return ops_write.Refused{val_idx, .Partial} }
		kname := read_key_into(doc, r, c, key, key_scratch) or_return
		if hint < nch && tree.nodes[sn.children[hint]].name == kname {
			dst_vals[hint] = val
			hint += 1
		} else if has_map {
			if j, ok := field_maps[node_idx].slots[kname]; ok {
				dst_vals[j] = val
				hint = j + 1
			}
		} else {
			for cidx, j in sn.children {
				if tree.nodes[cidx].name == kname {
					dst_vals[j] = val
					hint = j + 1
					break
				}
			}
		}
	}
	return nil
}

// Dremel contract: `parent_def` is the highest def level established by enclosing present ancestors,
// and `rep_level` is the repetition level of the first emitted leaf value in this subtree (subsequent
// elements of a `.List`/`.Repeated`/`.Map` use `sn.inner_rep`). A `null` on a bare `.Repeated` field
// collapses to an empty list (`[]`) because Parquet bare REPEATED has no distinct null level.
@(private = "file", require_results)
shred_push_node :: proc(
	tree: ^Schema_Tree,
	field_maps: []Struct_Field_Map,
	node_idx: int,
	doc: ^tape.Document,
	r: tape.Reader,
	val_idx: tape.Node_Index,
	rep_level: u32,
	parent_def: u32,
	leaf_bufs: []Leaf_Buf,
	scratch: ^Shred_Scratch,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error {
	if u64(len(scratch.stack)) > u64(tape.DEFAULT_DEPTH) {
		return ops_write.Refused{val_idx if val_idx != tape.NO_NODE else 0, .Malformed}
	}
	sn := &tree.nodes[node_idx]
	is_null := val_idx == tape.NO_NODE || doc.nodes[val_idx].kind == .Null

	switch sn.kind {
	case .Leaf:
		li := sn.leaf_lo
		lf := &tree.leaves[li]
		lb := &leaf_bufs[li]
		if is_null {
			if sn.def_level <= parent_def {
				return ops_write.Refused{val_idx if val_idx != tape.NO_NODE else 0, .No_Spelling}
			}
			lb.num_values += 1
			lb.null_count += 1
			if lf.max_def > 0 {
				append(&lb.defs, parent_def) or_return
			}
			if lf.max_rep > 0 {
				append(&lb.reps, rep_level) or_return
			}
			return nil
		}
		lb.num_values += 1
		if lf.max_def > 0 {
			append(&lb.defs, lf.max_def) or_return
		}
		if lf.max_rep > 0 {
			append(&lb.reps, rep_level) or_return
		}
		append(&lb.vals, val_idx) or_return
		return nil

	case .Struct:
		if is_null {
			if sn.def_level <= parent_def {
				return ops_write.Refused{val_idx if val_idx != tape.NO_NODE else 0, .No_Spelling}
			}
			shred_null_subtree(tree, sn, rep_level, parent_def, leaf_bufs) or_return
			return nil
		}
		if doc.nodes[val_idx].kind != .Object {
			return ops_write.Refused{val_idx, .No_Spelling}
		}
		if doc.nodes[val_idx].spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{val_idx, .Partial}
		}
		nch := len(sn.children)
		if nch == 0 {
			return nil
		}
		val_base := len(scratch.val_pool)
		need := val_base + nch
		if need > cap(scratch.val_pool) {
			non_zero_reserve(&scratch.val_pool, max(need, cap(scratch.val_pool) * 2)) or_return
		}
		non_zero_resize(&scratch.val_pool, need) or_return
		collect_struct_fields(tree, field_maps, node_idx, doc, r, val_idx, scratch.val_pool[val_base:need], key_scratch, a) or_return
		append(&scratch.stack, Shred_Frame{
			kind       = .Struct,
			node_idx   = node_idx,
			val_idx    = val_idx,
			rep_level  = rep_level,
			parent_def = sn.def_level,
			val_base   = val_base,
			val_len    = nch,
			next_child = 0,
		}) or_return
		return nil

	case .List, .Repeated:
		if is_null {
			if sn.kind == .Repeated {
				shred_null_subtree(tree, sn, rep_level, parent_def, leaf_bufs) or_return
				return nil
			}
			if sn.def_level <= parent_def {
				return ops_write.Refused{val_idx if val_idx != tape.NO_NODE else 0, .No_Spelling}
			}
			shred_null_subtree(tree, sn, rep_level, parent_def, leaf_bufs) or_return
			return nil
		}
		if doc.nodes[val_idx].kind != .Array {
			return ops_write.Refused{val_idx, .No_Spelling}
		}
		if doc.nodes[val_idx].spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{val_idx, .Partial}
		}
		c, p, cerr := tape.children(r, val_idx, a)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{val_idx, .Partial} }
		if _, aerr := append(&scratch.stack, Shred_Frame{
			kind       = .List,
			node_idx   = node_idx,
			val_idx    = val_idx,
			rep_level  = rep_level,
			parent_def = parent_def,
			iter       = c,
		}); aerr != nil {
			tape.destroy_children(&c)
			return aerr
		}
		return nil

	case .Map:
		if is_null {
			if sn.def_level <= parent_def {
				return ops_write.Refused{val_idx if val_idx != tape.NO_NODE else 0, .No_Spelling}
			}
			shred_null_subtree(tree, sn, rep_level, parent_def, leaf_bufs) or_return
			return nil
		}
		if doc.nodes[val_idx].spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{val_idx, .Partial}
		}
		vk := doc.nodes[val_idx].kind
		fkind: Shred_Frame_Kind
		if sn.map_str_keys && vk == .Object {
			fkind = .Map_Obj
		} else if vk == .Array {
			fkind = .Map_Arr
		} else {
			return ops_write.Refused{val_idx, .No_Spelling}
		}
		c, p, cerr := tape.children(r, val_idx, a)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{val_idx, .Partial} }
		if _, aerr := append(&scratch.stack, Shred_Frame{
			kind       = fkind,
			node_idx   = node_idx,
			val_idx    = val_idx,
			rep_level  = rep_level,
			parent_def = parent_def,
			iter       = c,
		}); aerr != nil {
			tape.destroy_children(&c)
			return aerr
		}
		return nil
	}
	return ops_write.Refused{val_idx if val_idx != tape.NO_NODE else 0, .No_Spelling}
}

// Iteratively shreds one root row object into per-leaf Dremel `(def, rep, val)` buffers.
@(private = "file", require_results)
shred_row :: proc(
	tree: ^Schema_Tree,
	field_maps: []Struct_Field_Map,
	doc: ^tape.Document,
	r: tape.Reader,
	row_at: tape.Node_Index,
	leaf_bufs: []Leaf_Buf,
	scratch: ^Shred_Scratch,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error {
	clear(&scratch.stack)
	clear(&scratch.val_pool)
	defer if len(scratch.stack) > 0 || len(scratch.val_pool) > 0 {
		for &fr in scratch.stack {
			if fr.kind != .Struct {
				tape.destroy_children(&fr.iter)
			}
		}
		clear(&scratch.stack)
		clear(&scratch.val_pool)
	}

	shred_push_node(tree, field_maps, tree.root, doc, r, row_at, 0, 0, leaf_bufs, scratch, key_scratch, a) or_return

	for len(scratch.stack) > 0 {
		top := &scratch.stack[len(scratch.stack) - 1]
		sn := &tree.nodes[top.node_idx]
		switch top.kind {
		case .Struct:
			if top.next_child >= top.val_len {
				val_base := top.val_base
				pop(&scratch.stack)
				non_zero_resize(&scratch.val_pool, val_base) or_return
				continue
			}
			j := top.next_child
			top.next_child = j + 1
			cidx := sn.children[j]
			cval := scratch.val_pool[top.val_base + j]
			rep := top.rep_level
			pdef := top.parent_def
			shred_push_node(tree, field_maps, cidx, doc, r, cval, rep, pdef, leaf_bufs, scratch, key_scratch, a) or_return

		case .List:
			_, eval, cp := tape.next_child(r, &top.iter)
			if cp == .Missing {
				rep := top.rep_level
				pdef := top.parent_def
				cnt := top.count
				tape.destroy_children(&top.iter)
				pop(&scratch.stack)
				if cnt == 0 {
					empty_def := pdef if sn.kind == .Repeated else sn.def_level
					shred_null_subtree(tree, sn, rep, empty_def, leaf_bufs) or_return
				}
				continue
			}
			if cp != .Found {
				return ops_write.Refused{top.val_idx, .Partial}
			}
			elem_rep := top.rep_level if top.count == 0 else sn.inner_rep
			top.count += 1
			shred_push_node(tree, field_maps, sn.children[0], doc, r, eval, elem_rep, sn.inner_def, leaf_bufs, scratch, key_scratch, a) or_return

		case .Map_Obj, .Map_Arr:
			if top.has_pending_val {
				top.has_pending_val = false
				pv := top.pending_val
				prep := top.pending_rep
				shred_push_node(tree, field_maps, sn.children[1], doc, r, pv, prep, sn.inner_def, leaf_bufs, scratch, key_scratch, a) or_return
				continue
			}
			k_raw, v_raw, cp := tape.next_child(r, &top.iter)
			if cp == .Missing {
				rep := top.rep_level
				cnt := top.count
				tape.destroy_children(&top.iter)
				pop(&scratch.stack)
				if cnt == 0 {
					shred_null_subtree(tree, sn, rep, sn.def_level, leaf_bufs) or_return
				}
				continue
			}
			if cp != .Found {
				return ops_write.Refused{top.val_idx, .Partial}
			}
			k_at, v_node := k_raw, v_raw
			if top.kind == .Map_Obj {
				if k_at == tape.NO_NODE {
					return ops_write.Refused{top.val_idx, .No_Spelling}
				}
			} else {
				entry_at := v_raw
				if doc.nodes[entry_at].kind != .Object {
					return ops_write.Refused{entry_at, .No_Spelling}
				}
				if doc.nodes[entry_at].spelling & tape.CONTAINER_PARTIAL != 0 {
					return ops_write.Refused{entry_at, .Partial}
				}
				ka, kp := tape.member(r, entry_at, tree.nodes[sn.children[0]].name)
				if kp == .Not_Loaded {
					return ops_write.Refused{entry_at, .Partial}
				}
				if kp != .Found {
					return ops_write.Refused{entry_at, .No_Spelling}
				}
				va, vp := tape.member(r, entry_at, tree.nodes[sn.children[1]].name)
				if vp == .Not_Loaded {
					return ops_write.Refused{entry_at, .Partial}
				}
				k_at = ka
				v_node = va if vp == .Found else tape.NO_NODE
			}
			entry_rep := top.rep_level if top.count == 0 else sn.inner_rep
			top.count += 1
			top.pending_val = v_node
			top.pending_rep = entry_rep
			top.has_pending_val = true
			shred_push_node(tree, field_maps, sn.children[0], doc, r, k_at, entry_rep, sn.inner_def, leaf_bufs, scratch, key_scratch, a) or_return
		}
	}
	return nil
}

@(private = "file", require_results)
encode_nested_row_group :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	tree: ^Schema_Tree,
	field_maps: []Struct_Field_Map,
	leaf_paths: [][]string,
	enc: Encode_Options,
	leaf_bufs: []Leaf_Buf,
	shred_scratch: ^Shred_Scratch,
	ds: ^Dict_Scratch,
	text_scratch: ^[dynamic]u8,
	tw: ^Thrift_Writer,
	page_buf: ^[dynamic]u8,
	comp_scratch: ^[dynamic]u8,
	level_rle: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (rg: Row_Group, err: Write_Error) {
	rg_start_off := file_pos^
	n_leaves := len(tree.leaves)
	for &lb in leaf_bufs {
		clear(&lb.defs)
		clear(&lb.reps)
		clear(&lb.vals)
		lb.num_values = 0
		lb.null_count = 0
	}

	r := tape.Reader{doc = doc}
	for row_at in rows {
		if doc.nodes[row_at].kind != .Object {
			return {}, ops_write.Refused{row_at, .Not_A_Table}
		}
		shred_row(tree, field_maps, doc, r, row_at, leaf_bufs, shred_scratch, text_scratch, a) or_return
	}

	chunks, cerr := make([]Column_Chunk, n_leaves, a)
	if cerr != nil { return {}, cerr }
	rg = Row_Group{
		columns     = chunks,
		num_rows    = i64(len(rows)),
		file_offset = rg_start_off,
	}
	defer if err != nil {
		destroy_written_row_group(&rg, a)
	}

	for &lf, li in tree.leaves {
		lb := &leaf_bufs[li]
		cc := write_leaf_chunk(
			out,
			file_pos,
			doc,
			lf.elem,
			leaf_paths[li],
			lb.num_values,
			lb.null_count,
			lf.max_def,
			lf.max_rep,
			lb.defs[:],
			lb.reps[:],
			lb.vals[:],
			enc.codec,
			enc.use_dictionary,
			enc.use_delta,
			ds,
			text_scratch,
			tw,
			page_buf,
			comp_scratch,
			level_rle,
			a,
		) or_return
		rg.columns[li] = cc
		rg.total_byte_size += cc.meta_data.total_uncompressed_size
		rg.total_compressed_size += cc.meta_data.total_compressed_size
		if out.err != nil { return {}, out.err }
	}
	return rg, nil
}

@(private, require_results)
write_nested_doc_to_out :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	schema: []Schema_Element,
	tree: ^Schema_Tree,
	enc: Encode_Options,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	n_leaves := len(tree.leaves)
	leaf_paths, lp_err := build_leaf_paths(schema, n_leaves, a)
	if lp_err != nil { return {}, ops_write.typed_error(lp_err) }
	defer {
		for p in leaf_paths { delete(p, a) }
		delete(leaf_paths, a)
	}

	field_maps := build_struct_field_maps(tree, a) or_return
	defer destroy_struct_field_maps(field_maps, a)

	// Leading magic `"PAR1"`.
	ops_write.put(out, transmute([]u8)string(MAGIC))
	file_pos := i64(4)

	rg_size := enc.row_group_rows if enc.row_group_rows > 0 else DEFAULT_ROW_GROUP_ROWS
	n_rgs := (len(rows) - 1) / rg_size + 1 if len(rows) > 0 else 0
	row_groups := make([dynamic]Row_Group, 0, n_rgs, a) or_return
	defer {
		for &rg in row_groups {
			destroy_written_row_group(&rg, a)
		}
		delete(row_groups)
	}

	tw: Thrift_Writer
	tw_init(&tw, a)
	defer tw_destroy(&tw)

	if enc.runner != nil && enc.runner.threads > 0 && n_rgs >= 2 {
		write_nested_row_groups_parallel(out, &file_pos, &row_groups, doc, rows, rg_size, n_rgs, tree, field_maps, leaf_paths, enc, a) or_return
		write_parquet_footer(out, &tw, schema, i64(len(rows)), row_groups[:]) or_return
		return doc.present, nil
	}

	leaf_bufs := make([]Leaf_Buf, n_leaves, a) or_return
	for &lb in leaf_bufs {
		lb.defs.allocator = a
		lb.reps.allocator = a
		lb.vals.allocator = a
	}
	defer destroy_leaf_bufs(leaf_bufs, a)

	shred_scratch: Shred_Scratch
	shred_scratch_init(&shred_scratch, a)
	defer shred_scratch_destroy(&shred_scratch)

	comp_scratch := make([dynamic]u8, a)
	defer delete(comp_scratch)
	page_buf := make([dynamic]u8, a)
	defer delete(page_buf)
	level_rle := make([dynamic]u8, a)
	defer delete(level_rle)
	dict_scratch: Dict_Scratch
	dict_scratch_init(&dict_scratch, a)
	defer dict_scratch_destroy(&dict_scratch)

	for start := 0; start < len(rows); {
		rg_rows := min(rg_size, len(rows) - start)
		end := start + rg_rows
		rg := encode_nested_row_group(
			out,
			&file_pos,
			doc,
			rows[start:end],
			tree,
			field_maps,
			leaf_paths,
			enc,
			leaf_bufs,
			&shred_scratch,
			&dict_scratch,
			text_scratch,
			&tw,
			&page_buf,
			&comp_scratch,
			&level_rle,
			a,
		) or_return
		if _, aerr := append(&row_groups, rg); aerr != nil {
			destroy_written_row_group(&rg, a)
			return {}, aerr
		}
		start = end
	}

	write_parquet_footer(out, &tw, schema, i64(len(rows)), row_groups[:]) or_return
	return doc.present, nil
}

@(private = "file", require_results)
write_nested_row_groups_parallel :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	row_groups: ^[dynamic]Row_Group,
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	rg_size: int,
	n_rgs: int,
	tree: ^Schema_Tree,
	field_maps: []Struct_Field_Map,
	leaf_paths: [][]string,
	enc: Encode_Options,
	a: runtime.Allocator,
) -> Write_Error {
	Par_Nested_RG :: struct {
		out: ops_write.Out,
		rg:  Row_Group,
		err: Write_Error,
	}

	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, a)
	w_alloc := hook.locked_allocator(&locked)

	results, rerr := make([]Par_Nested_RG, n_rgs, a)
	if rerr != nil { return rerr }
	defer {
		for &rr in results {
			ops_write.out_drop(&rr.out)
			destroy_written_row_group(&rr.rg, a)
		}
		delete(results, a)
	}

	Par_Nested_Ctx :: struct {
		doc:        ^tape.Document,
		rows:       []tape.Node_Index,
		rg_size:    int,
		tree:       ^Schema_Tree,
		field_maps: []Struct_Field_Map,
		leaf_paths: [][]string,
		enc:        Encode_Options,
		results:    []Par_Nested_RG,
		allocator:  runtime.Allocator,
	}

	wctx := Par_Nested_Ctx{
		doc        = doc,
		rows       = rows,
		rg_size    = rg_size,
		tree       = tree,
		field_maps = field_maps,
		leaf_paths = leaf_paths,
		enc        = enc,
		results    = results,
		allocator  = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, rgi: int) {
		c := (^Par_Nested_Ctx)(raw_ctx)
		res := &c.results[rgi]
		start := rgi * c.rg_size
		rg_rows := min(c.rg_size, len(c.rows) - start)
		end := start + rg_rows

		if serr := ops_write.out_start(&res.out, c.allocator, {}, 4096); serr != nil {
			res.err = serr
			return
		}
		leaf_bufs, lberr := make([]Leaf_Buf, len(c.tree.leaves), c.allocator)
		if lberr != nil { res.err = lberr; return }
		for &lb in leaf_bufs {
			lb.defs.allocator = c.allocator
			lb.reps.allocator = c.allocator
			lb.vals.allocator = c.allocator
		}
		defer destroy_leaf_bufs(leaf_bufs, c.allocator)

		shred_scratch: Shred_Scratch
		shred_scratch_init(&shred_scratch, c.allocator)
		defer shred_scratch_destroy(&shred_scratch)

		comp_scratch := make([dynamic]u8, c.allocator)
		defer delete(comp_scratch)
		page_buf := make([dynamic]u8, c.allocator)
		defer delete(page_buf)
		level_rle := make([dynamic]u8, c.allocator)
		defer delete(level_rle)
		text_scratch := make([dynamic]u8, c.allocator)
		defer delete(text_scratch)
		dict_scratch: Dict_Scratch
		dict_scratch_init(&dict_scratch, c.allocator)
		defer dict_scratch_destroy(&dict_scratch)
		tw: Thrift_Writer
		tw_init(&tw, c.allocator)
		defer tw_destroy(&tw)

		local_pos := i64(0)
		rg, werr := encode_nested_row_group(
			&res.out,
			&local_pos,
			c.doc,
			c.rows[start:end],
			c.tree,
			c.field_maps,
			c.leaf_paths,
			c.enc,
			leaf_bufs,
			&shred_scratch,
			&dict_scratch,
			&text_scratch,
			&tw,
			&page_buf,
			&comp_scratch,
			&level_rle,
			c.allocator,
		)
		if werr != nil {
			res.err = werr
			return
		}
		res.rg = rg
	}

	tape.fan_each(enc.runner, n_rgs, worker, &wctx)

	for &rr in results {
		if rr.err != nil { return rr.err }
	}

	for &rr in results {
		rg_base := file_pos^
		if rr.out.cursor > 0 {
			ops_write.put(out, rr.out.buf[:rr.out.cursor])
			if out.err != nil { return out.err }
			file_pos^ += i64(rr.out.cursor)
		}
		ops_write.out_drop(&rr.out)

		rr.rg.file_offset = rg_base
		for &cc in rr.rg.columns {
			cc.file_offset += rg_base
			cc.meta_data.data_page_offset += rg_base
			if cc.meta_data.has_dictionary_page {
				cc.meta_data.dictionary_page_offset += rg_base
			}
		}
		if _, aerr := append(row_groups, rr.rg); aerr != nil {
			return aerr
		}
		rr.rg.columns = nil
	}
	return nil
}
