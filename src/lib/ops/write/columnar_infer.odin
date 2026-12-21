package write

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared iterative, O(1)-map-backed columnar schema inference tree and streaming prescan accumulator
// (`Columnar_Node`, `columnar_infer_object_rows`, `Columnar_Accum`), consumed by Arrow and Parquet writers.

@(private)
Columnar_Kind :: enum u8 {
	Null,
	Boolean,
	Int64,
	Double,
	Utf8,
	Binary,
	List,
	Struct,
}

Columnar_Node :: struct {
	name:           string,
	kind:           Columnar_Kind,
	num:            tape.Number_Domain,
	date_kind:      tape.Date_Kind,
	time_utc:       bool,
	nullable:       bool,
	seen:           bool,
	non_null_count: u32, // `< 2^32` row/instance bound
	occ_count:      u32, // `< 2^32` row/instance bound
	last_visit:     u64,
	first_at:       tape.Node_Index,
	elem:           ^Columnar_Node,
	next_free:      ^Columnar_Node, // intrusive LIFO link used only by `columnar_node_destroy`
	children:       [dynamic]^Columnar_Node,
	child_map:      map[string]int, // lazily built when `len(children) > 16`
}

Nested_Policy :: enum u8 {
	Stop,
	Refuse,
	Allow,
}

Columnar_Infer_Config :: struct {
	elem_name:              string,        // synthetic list element field name (`"item"` / `"element"`)
	max_depth:              u64,
	list_depth_step:        u64,           // depth increment per list level (1 for Arrow, 2 for Parquet 3-level list)
	start_depth:            u64,           // initial depth at top-level row cell (0 for Arrow, 1 for Parquet)
	depth_refusal:          Refusal,
	nested_struct_nullable: bool,          // mark newly discovered nested struct children nullable immediately
	check_time_utc:         bool,
	nested:                 Nested_Policy,
}

Columnar_Infer_Frame :: struct {
	dst:       ^Columnar_Node,
	iter:      tape.Children,
	is_obj:    bool,
	cur_visit: u64,
	hint:      int,
	depth:     u64,
}

// Iterative intrusive-stack tree destruction (zero recursion, zero allocation).
columnar_node_destroy :: proc(root: ^Columnar_Node, a: runtime.Allocator) {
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

// Destroys a stack-owned root `Columnar_Node`'s children and containers without freeing `root` itself.
columnar_root_destroy :: proc(root: ^Columnar_Node, a: runtime.Allocator) {
	for c in root.children {
		columnar_node_destroy(c, a)
	}
	delete(root.children)
	delete(root.child_map)
}

@(require_results)
columnar_node_alloc :: proc(name: string, nullable: bool, a: runtime.Allocator) -> (^Columnar_Node, runtime.Allocator_Error) {
	nf, aerr := new(Columnar_Node, a)
	if aerr != nil || nf == nil {
		return nil, aerr if aerr != nil else .Out_Of_Memory
	}
	if len(name) > 0 {
		cl, cerr := strings.clone(name, a)
		if cerr != nil || len(cl) != len(name) || raw_data(cl) == nil {
			delete(cl, a)
			free(nf, a)
			return nil, cerr if cerr != nil else .Out_Of_Memory
		}
		nf.name = cl
	}
	nf.nullable = nullable
	nf.children.allocator = a
	nf.child_map.allocator = a
	return nf, nil
}

// Decodes an object key token into `scratch` (with zero-copy fast path for plain raw tokens).
@(require_results)
columnar_read_key_into :: #force_inline proc(
	doc: ^tape.Document,
	r: tape.Reader,
	c: tape.Children,
	key: tape.Node_Index,
	scratch: ^[dynamic]u8,
) -> (s: string, err: Error) {
	tok := tape.cell_key(r, c) if key == tape.NO_NODE else doc.nodes[key]
	if .Held not_in doc.flags && tok.spelling & tape.SPELLING_DECODE == 0 && (tok.kind == .String || tok.kind == .Plain) {
		return string(doc.src[tok.lo:][:tok.n]), nil
	}
	text, st := tape.decode_text_into(doc, tok, scratch)
	if st == .Ok {
		return text, nil
	}
	if st == .Out_Of_Memory {
		return "", runtime.Allocator_Error.Out_Of_Memory
	}
	return "", Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
}

// Inspects a date-tagged scalar node and verifies its spelling parses cleanly at microsecond resolution.
@(require_results)
columnar_node_date_kind :: proc(
	doc: ^tape.Document,
	at: tape.Node_Index,
	text_scratch: ^[dynamic]u8,
) -> (dk: tape.Date_Kind, time_utc: bool, err: runtime.Allocator_Error) {
	if .Dates not_in doc.flags {
		return .None, false, nil
	}
	dk = tape.date_kind(doc, at)
	if dk == .None {
		return .None, false, nil
	}
	t := doc.nodes[at]
	s: string
	if .Held not_in doc.flags && t.spelling & tape.SPELLING_DECODE == 0 {
		s = string(doc.src[t.lo:][:t.n])
	} else {
		decoded, st := tape.decode_text_into(doc, at, text_scratch)
		if st == .Out_Of_Memory {
			return .None, false, .Out_Of_Memory
		}
		if st != .Ok {
			return .None, false, nil
		}
		s = decoded
	}
	#partial switch dk {
	case .Local_Date:
		d, dok := spell.parse_date_days(s)
		return .Local_Date if (dok && d >= i64(min(i32)) && d <= i64(max(i32))) else .None, false, nil
	case .Local_Time:
		_, is_utc, tok := spell.parse_time_of_day(s, 6)
		return .Local_Time if tok else .None, is_utc if tok else false, nil
	case .Datetime, .Local_Datetime:
		_, _, tsok := spell.parse_timestamp(s, 6)
		return dk if tsok else .None, false, nil
	}
	return .None, false, nil
}

@(private = "file", require_results)
columnar_merge_number :: #force_inline proc(
	doc: ^tape.Document,
	src: []u8,
	at: tape.Node_Index,
	t: tape.Node,
	fast_text_num: bool,
	is_dsv: bool,
	dst: ^Columnar_Node,
) -> Error {
	cur := dst.num
	if intrinsics.expect(cur == .None && dst.seen, false) {
		if is_dsv {
			dst.kind, dst.num, dst.date_kind, dst.time_utc, dst.seen = .Utf8, .None, .None, false, true
			return nil
		}
		return Refused{at, .No_Spelling}
	}
	next, ok := tape.widen_number_node(cur, doc, src, at, t, fast_text_num)
	if intrinsics.expect(!ok, false) {
		if is_dsv {
			dst.kind, dst.num, dst.date_kind, dst.time_utc, dst.seen = .Utf8, .None, .None, false, true
			return nil
		}
		return Refused{at, .No_Spelling}
	}
	if intrinsics.expect(next != cur, false) {
		dst.num = next
		dst.kind = .Double if next == .Float else .Int64
		dst.seen = true
	}
	return nil
}

@(private = "file", require_results)
columnar_lookup_or_add_idx :: #force_inline proc(
	dst: ^Columnar_Node,
	kname: string,
	hint: ^int,
	new_nullable: bool,
	a: runtime.Allocator,
) -> (idx: int, err: runtime.Allocator_Error) {
	if intrinsics.expect(hint^ < len(dst.children) && dst.children[hint^].name == kname, true) {
		idx = hint^
		hint^ += 1
		return idx, nil
	}
	return columnar_lookup_or_add_slow(dst, kname, hint, new_nullable, a)
}

@(private = "file", cold, require_results)
columnar_lookup_or_add_slow :: #force_no_inline proc(
	dst: ^Columnar_Node,
	kname: string,
	hint: ^int,
	new_nullable: bool,
	a: runtime.Allocator,
) -> (idx: int, err: runtime.Allocator_Error) {
	if len(dst.child_map) > 0 {
		if j, ok := dst.child_map[kname]; ok {
			hint^ = j + 1
			return j, nil
		}
	} else {
		for existing, j in dst.children {
			if existing.name == kname {
				hint^ = j + 1
				return j, nil
			}
		}
	}
	nf := columnar_node_alloc(kname, new_nullable, a) or_return
	if _, perr := append(&dst.children, nf); perr != nil {
		columnar_node_destroy(nf, a)
		return -1, perr
	}
	new_idx := len(dst.children) - 1
	if len(dst.child_map) > 0 {
		if rerr := reserve(&dst.child_map, len(dst.child_map) + 1); rerr != nil {
			pop(&dst.children)
			columnar_node_destroy(nf, a)
			return -1, rerr
		}
		dst.child_map[nf.name] = new_idx
	} else if len(dst.children) > 16 {
		if rerr := reserve(&dst.child_map, len(dst.children)); rerr != nil {
			pop(&dst.children)
			columnar_node_destroy(nf, a)
			return -1, rerr
		}
		for c, j in dst.children {
			dst.child_map[c.name] = j
		}
	}
	hint^ = len(dst.children)
	return new_idx, nil
}

// Inline scalar fast path shared by `columnar_infer_object_rows`, `columnar_merge_value`, and `parquet/write_infer`.
// Returns `handled = true` for all scalars (including error on type mismatch), `handled = false` for `.Array`/`.Object`.
@(require_results)
columnar_merge_scalar :: #force_inline proc(
	doc: ^tape.Document,
	src: []u8,
	at: tape.Node_Index,
	t: tape.Node,
	dst: ^Columnar_Node,
	fast_text_num: bool,
	check_time_utc: bool,
	is_dsv: bool,
	text_scratch: ^[dynamic]u8,
) -> (handled: bool, err: Error) {
	#partial switch t.kind {
	case .Null:
		dst.nullable = true
		return true, nil
	case .True, .False:
		if !dst.seen {
			dst.kind, dst.seen = .Boolean, true
		} else if dst.kind != .Boolean {
			if is_dsv && dst.kind != .Binary {
				dst.kind, dst.num, dst.date_kind, dst.time_utc = .Utf8, .None, .None, false
			} else {
				return true, Refused{at, .No_Spelling}
			}
		}
		return true, nil
	case .Number:
		return true, columnar_merge_number(doc, src, at, t, fast_text_num, is_dsv, dst)
	case .String, .Plain:
		if !dst.seen {
			dst.kind, dst.seen = .Utf8, true
			if .Dates in doc.flags {
				dk, tu, derr := columnar_node_date_kind(doc, at, text_scratch)
				if derr != nil {
					return true, derr
				}
				if dk != .None {
					dst.date_kind = dk
					dst.time_utc = tu
				}
			}
		} else if dst.kind != .Utf8 {
			if is_dsv && dst.kind != .Binary {
				dst.kind, dst.num, dst.date_kind, dst.time_utc = .Utf8, .None, .None, false
			} else {
				return true, Refused{at, .No_Spelling}
			}
		} else if dst.date_kind != .None {
			if .Dates not_in doc.flags {
				dst.date_kind = .None
				dst.time_utc = false
			} else {
				dk, tu, derr := columnar_node_date_kind(doc, at, text_scratch)
				if derr != nil {
					return true, derr
				}
				if dk != dst.date_kind || (check_time_utc && dk == .Local_Time && tu != dst.time_utc) {
					dst.date_kind = .None
					dst.time_utc = false
				}
			}
		}
		return true, nil
	case .Bytes:
		if !dst.seen {
			dst.kind, dst.seen = .Binary, true
		} else if dst.kind != .Binary {
			return true, Refused{at, .No_Spelling}
		}
		return true, nil
	}
	return false, nil
}

@(private = "file", require_results)
columnar_push_container :: #force_inline proc(
	r: tape.Reader,
	at: tape.Node_Index,
	t: tape.Node,
	dst: ^Columnar_Node,
	cfg: ^Columnar_Infer_Config,
	visit_seq: ^u64,
	stack: ^[dynamic]Columnar_Infer_Frame,
	a: runtime.Allocator,
	depth: u64,
) -> Error {
	if intrinsics.expect(depth > cfg.max_depth, false) {
		return Refused{at, cfg.depth_refusal}
	}
	#partial switch t.kind {
	case .Array:
		step := cfg.list_depth_step if cfg.list_depth_step > 0 else 1
		if step > 1 && depth + step > cfg.max_depth {
			return Refused{at, cfg.depth_refusal}
		}
		if !dst.seen {
			dst.kind, dst.seen = .List, true
			if dst.elem == nil {
				ef, aerr := columnar_node_alloc(cfg.elem_name, false, a)
				if aerr != nil { return aerr }
				dst.elem = ef
			}
		} else if dst.kind != .List {
			return Refused{at, .No_Spelling}
		}
		if intrinsics.expect(t.spelling & tape.CONTAINER_PARTIAL != 0, false) {
			return Refused{at, .Partial}
		}
		c, p, cerr := tape.children(r, at, a)
		if cerr != nil { return cerr }
		if p != .Found { return Refused{at, .Partial} }
		if _, aerr := append(stack, Columnar_Infer_Frame{
			dst    = dst.elem,
			iter   = c,
			is_obj = false,
			depth  = depth + step,
		}); aerr != nil {
			tape.destroy_children(&c)
			return aerr
		}
		return nil
	case .Object:
		if !dst.seen {
			dst.kind, dst.seen, dst.first_at = .Struct, true, at
		} else if dst.kind != .Struct {
			return Refused{at, .No_Spelling}
		}
		if intrinsics.expect(t.spelling & tape.CONTAINER_PARTIAL != 0, false) {
			return Refused{at, .Partial}
		}
		c, p, cerr := tape.children(r, at, a)
		if cerr != nil { return cerr }
		if p != .Found { return Refused{at, .Partial} }
		visit_seq^ += 1
		dst.non_null_count += 1
		cur_visit := visit_seq^
		if _, aerr := append(stack, Columnar_Infer_Frame{
			dst       = dst,
			iter      = c,
			is_obj    = true,
			cur_visit = cur_visit,
			hint      = 0,
			depth     = depth + 1,
		}); aerr != nil {
			tape.destroy_children(&c)
			return aerr
		}
		return nil
	}
	return Refused{at, .No_Spelling}
}

@(private = "file", require_results)
columnar_merge_container :: #force_no_inline proc(
	doc: ^tape.Document,
	r: tape.Reader,
	at: tape.Node_Index,
	t0: tape.Node,
	dst: ^Columnar_Node,
	fast_text_num: bool,
	is_dsv: bool,
	cfg: ^Columnar_Infer_Config,
	visit_seq: ^u64,
	stack: ^[dynamic]Columnar_Infer_Frame,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (err: Error) #no_bounds_check {
	defer if err != nil {
		for &fr in stack^ {
			tape.destroy_children(&fr.iter)
		}
		clear(stack)
	}
	columnar_push_container(r, at, t0, dst, cfg, visit_seq, stack, a, cfg.start_depth) or_return
	src := doc.src
	nodes := raw_data(doc.nodes)
	check_utc := cfg.check_time_utc
	max_depth := cfg.max_depth
	nested_null := cfg.nested_struct_nullable
	for len(stack^) > 0 {
		top := &stack[len(stack^) - 1]
		key, val, cp := tape.next_child(r, &top.iter)
		if cp == .Missing {
			tape.destroy_children(&top.iter)
			pop(stack)
			continue
		}
		if intrinsics.expect(cp != .Found, false) {
			return Refused{at, .Partial}
		}
		depth := top.depth
		target: ^Columnar_Node
		if top.is_obj {
			kname := columnar_read_key_into(doc, r, top.iter, key, text_scratch) or_return
			ci := columnar_lookup_or_add_idx(top.dst, kname, &top.hint, nested_null, a) or_return
			child := top.dst.children[ci]
			if child.last_visit != top.cur_visit {
				child.last_visit = top.cur_visit
				child.occ_count += 1
			}
			target = child
		} else {
			target = top.dst
		}
		vt := nodes[val]
		if intrinsics.expect(depth <= max_depth, true) {
			if handled, serr := columnar_merge_scalar(doc, src, val, vt, target, fast_text_num, check_utc, is_dsv, text_scratch); handled {
				if serr != nil { return serr }
				continue
			}
		}
		columnar_push_container(r, val, vt, target, cfg, visit_seq, stack, a, depth) or_return
	}
	return nil
}

// Iteratively merges the subtree rooted at `at` into `dst` (zero recursion).
@(require_results)
columnar_merge_value :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	at: tape.Node_Index,
	dst: ^Columnar_Node,
	fast_text_num: bool,
	cfg: Columnar_Infer_Config,
	visit_seq: ^u64,
	stack: ^[dynamic]Columnar_Infer_Frame,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (err: Error) {
	cfg := cfg
	t0 := doc.nodes[at]
	is_dsv := doc.format != nil && doc.format.options == .Dsv
	if cfg.start_depth <= cfg.max_depth {
		if handled, serr := columnar_merge_scalar(doc, doc.src, at, t0, dst, fast_text_num, cfg.check_time_utc, is_dsv, text_scratch); handled {
			return serr
		}
	}
	return columnar_merge_container(doc, r, at, t0, dst, fast_text_num, is_dsv, &cfg, visit_seq, stack, text_scratch, a)
}

// Infers/merges column types across general object rows into `root.children` (shared by whole-table and streaming prescan).
// Gathers the duplicate-policy winning value per column per row so dropped duplicate keys never widen the schema.
// Precondition: callers must group `.Group` documents beforehand (ungrouped `.Group` resolves as `.First`).
@(require_results)
columnar_infer_object_rows :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	root: ^Columnar_Node,
	row_vals: ^[dynamic]tape.Node_Index,
	rows_seen: ^u64,
	cfg: Columnar_Infer_Config,
	visit_seq: ^u64,
	stack: ^[dynamic]Columnar_Infer_Frame,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (has_nested: bool, err: Error) {
	cfg := cfg
	fast_text_num := tape.has_fast_text_numbers(doc)
	is_dsv := doc.format != nil && doc.format.options == .Dsv
	dups_policy := tape.read_dups(doc.format, .Default) if doc.format != nil else .Last
	keep_first_dup := dups_policy == .First || dups_policy == .Group
	r := tape.Reader{doc = doc}
	for row_at in rows {
		if doc.nodes[row_at].kind != .Object {
			return false, Refused{row_at, .Not_A_Table}
		}
		c, p, cherr := tape.children(r, row_at, a)
		if cherr != nil { return false, cherr }
		if p != .Found {
			tape.destroy_children(&c)
			return false, Refused{row_at, .Partial}
		}
		if rerr := resize(row_vals, len(root.children)); rerr != nil {
			tape.destroy_children(&c)
			return false, rerr
		}
		for &v in row_vals^ { v = tape.NO_NODE }

		hint := 0
		for {
			key, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found {
				tape.destroy_children(&c)
				return false, Refused{row_at, .Partial}
			}
			kname, kerr := columnar_read_key_into(doc, r, c, key, text_scratch)
			if kerr != nil {
				tape.destroy_children(&c)
				return false, kerr
			}
			ci, cerr := columnar_lookup_or_add_idx(root, kname, &hint, rows_seen^ > 0, a)
			if cerr != nil {
				tape.destroy_children(&c)
				return false, cerr
			}
			if ci == len(row_vals^) {
				if _, verr := append(row_vals, tape.NO_NODE); verr != nil {
					tape.destroy_children(&c)
					return false, verr
				}
			}
			if !keep_first_dup || row_vals[ci] == tape.NO_NODE {
				row_vals[ci] = val
			}
		}
		tape.destroy_children(&c)

		for col, ci in root.children {
			val := row_vals[ci]
			if val == tape.NO_NODE {
				col.nullable = true
				continue
			}
			col.occ_count += 1
			vt := doc.nodes[val]
			if intrinsics.expect(cfg.start_depth <= cfg.max_depth, true) {
				if handled, serr := columnar_merge_scalar(doc, doc.src, val, vt, col, fast_text_num, cfg.check_time_utc, is_dsv, text_scratch); handled {
					if serr != nil { return false, serr }
					continue
				}
			}
			switch cfg.nested {
			case .Stop:
				if vt.kind == .Array || vt.kind == .Object {
					return true, nil
				}
			case .Refuse:
				if vt.kind == .Array || vt.kind == .Object {
					return false, Refused{val, .No_Spelling}
				}
			case .Allow:
			}
			if cfg.start_depth <= cfg.max_depth {
				columnar_merge_container(doc, r, val, vt, col, fast_text_num, is_dsv, &cfg, visit_seq, stack, text_scratch, a) or_return
			} else {
				columnar_merge_value(doc, r, val, col, fast_text_num, cfg, visit_seq, stack, text_scratch, a) or_return
			}
		}
		root.non_null_count += 1
		rows_seen^ += 1
	}
	return false, nil
}

// Recursively (iteratively) sorts children of `root` and all descendant structs/lists by field name.
// Clears `child_map` on sorted nodes (subsequent lookups must not read stale indices).
@(require_results)
columnar_sort_tree :: proc(root: ^Columnar_Node, work: ^[dynamic]^Columnar_Node) -> runtime.Allocator_Error {
	clear(work)
	append(work, root) or_return
	for len(work^) > 0 {
		n := pop(work)
		if len(n.children) > 1 {
			base_sort.by(n.children[:], proc(a, b: ^Columnar_Node) -> bool { return a.name < b.name })
			clear(&n.child_map)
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

// Shared whole-input flat schema prescan accumulator for streaming columnar writers (Arrow & Parquet).
Columnar_Accum :: struct {
	root:           Columnar_Node,
	row_vals:       [dynamic]tape.Node_Index,
	rows_buf:       [dynamic]tape.Node_Index,
	stack:          [dynamic]Columnar_Infer_Frame,
	text_scratch:   [dynamic]u8,
	rows_seen:      u64,
	visit_seq:      u64,
	cfg:            Columnar_Infer_Config,
	require_format: bool,
	allocator:      runtime.Allocator,
}

columnar_accum_init :: proc(acc: ^Columnar_Accum, cfg: Columnar_Infer_Config, require_format: bool, allocator: runtime.Allocator) {
	acc^ = {}
	acc.allocator = allocator
	acc.cfg = cfg
	acc.require_format = require_format
	acc.root.kind = .Struct
	acc.root.seen = true
	acc.root.children = make([dynamic]^Columnar_Node, 0, 16, allocator)
	acc.root.child_map.allocator = allocator
	acc.row_vals = make([dynamic]tape.Node_Index, 0, 16, allocator)
	acc.rows_buf.allocator = allocator
	acc.stack.allocator = allocator
	acc.text_scratch = make([dynamic]u8, 0, 256, allocator)
}

// Accumulates one document's rows into `acc`. Returns `ok = false, err = nil` on inference refusals or nested values,
// and `ok = false, err = .Out_Of_Memory` on allocation failure.
@(require_results)
columnar_accum_add :: proc(acc: ^Columnar_Accum, doc: ^tape.Document, root := tape.ROOT) -> (ok: bool, err: runtime.Allocator_Error) {
	a := acc.allocator
	if doc == nil || (acc.require_format && doc.format == nil) || len(doc.nodes) == 0 || u64(root) >= u64(len(doc.nodes)) {
		return false, nil
	}
	rn := doc.nodes[root]
	if rn.role != .Value || (rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0) {
		return false, nil
	}
	one_row := [1]tape.Node_Index{root}
	rows: []tape.Node_Index
	if rn.kind == .Object {
		rows = one_row[:]
	} else if rn.kind == .Array {
		if rerr := collect_table_rows_into(&acc.rows_buf, doc, root, a); rerr != nil {
			if ae, is_ae := rerr.(runtime.Allocator_Error); is_ae {
				return false, ae
			}
			return false, nil
		}
		rows = acc.rows_buf[:]
	} else {
		return false, nil
	}
	has_nested, ierr := columnar_infer_object_rows(
		doc, rows, &acc.root, &acc.row_vals, &acc.rows_seen,
		acc.cfg, &acc.visit_seq, &acc.stack, &acc.text_scratch, a,
	)
	if ierr != nil {
		if ae, is_ae := ierr.(runtime.Allocator_Error); is_ae {
			return false, ae
		}
		return false, nil
	}
	return !has_nested, nil
}

columnar_accum_destroy :: proc(acc: ^Columnar_Accum) {
	if acc == nil {
		return
	}
	a := acc.allocator
	if a.procedure != nil {
		columnar_root_destroy(&acc.root, a)
		delete(acc.row_vals)
		delete(acc.rows_buf)
		delete(acc.stack)
		delete(acc.text_scratch)
	}
	acc^ = {}
}
