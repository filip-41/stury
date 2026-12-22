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
	has_nanos:      bool,
	ns_overflow:    bool,
	dec_seen:       bool, // column holds exact `BINARY_NUM_TEXT` decimal numbers (e.g. from Arrow/Parquet)
	dec_int_digits: u8,   // max significant integer digits observed
	dec_scale:      u8,   // max fractional digits observed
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
	preserve_decimal:       bool,          // keep exact `BINARY_NUM_TEXT` decimals as Decimal (Arrow) instead of widening to Int64/Double (Parquet)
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

Date_Infer :: struct {
	kind:        tape.Date_Kind,
	time_utc:    bool,
	has_nanos:   bool,
	ns_overflow: bool,
}

// Inspects a date-tagged scalar node and verifies its spelling parses cleanly (nanosecond first, falling back to microsecond).
@(require_results)
columnar_node_date_kind :: proc(
	doc: ^tape.Document,
	at: tape.Node_Index,
	text_scratch: ^[dynamic]u8,
) -> (info: Date_Infer, err: runtime.Allocator_Error) {
	if .Dates not_in doc.flags {
		return {}, nil
	}
	dk := tape.date_kind(doc, at)
	if dk == .None {
		return {}, nil
	}
	t := doc.nodes[at]
	s: string
	if .Held not_in doc.flags && t.spelling & tape.SPELLING_DECODE == 0 {
		s = string(doc.src[t.lo:][:t.n])
	} else {
		decoded, st := tape.decode_text_into(doc, at, text_scratch)
		if st == .Out_Of_Memory {
			return {}, .Out_Of_Memory
		}
		if st != .Ok {
			return {}, nil
		}
		s = decoded
	}
	#partial switch dk {
	case .Local_Date:
		d, dok := spell.parse_date_days(s)
		return {kind = .Local_Date} if (dok && d >= i64(min(i32)) && d <= i64(max(i32))) else {}, nil
	case .Local_Time:
		val, is_utc, tok := spell.parse_time_of_day(s, 9)
		if !tok {
			return {}, nil
		}
		return {kind = .Local_Time, time_utc = is_utc, has_nanos = val % 1000 != 0}, nil
	case .Datetime, .Local_Datetime:
		val, _, tsok := spell.parse_timestamp(s, 9)
		if tsok {
			return {kind = dk, has_nanos = val % 1000 != 0}, nil
		}
		_, _, tsok6 := spell.parse_timestamp(s, 6)
		if tsok6 {
			return {kind = dk, ns_overflow = true}, nil
		}
		return {}, nil
	}
	return {}, nil
}

@(private)
dsv_widen_utf8 :: #force_inline proc "contextless" (dst: ^Columnar_Node) {
	dst.kind, dst.num, dst.date_kind, dst.time_utc, dst.has_nanos, dst.ns_overflow, dst.dec_seen, dst.dec_int_digits, dst.dec_scale, dst.seen = .Utf8, .None, .None, false, false, false, false, 0, 0, true
}

@(private = "file", require_results)
columnar_measure_decimal :: proc "contextless" (raw: []u8) -> (int_dig, frac_dig: u8, ok: bool) #no_bounds_check {
	n := len(raw)
	if n == 0 {
		return 0, 0, false
	}
	i := 0
	if raw[0] == '-' || raw[0] == '+' {
		i = 1
		if i >= n {
			return 0, 0, false
		}
	}
	// Strip leading zeros in integer part.
	for i < n && raw[i] == '0' {
		i += 1
	}
	idig := 0
	for i < n && raw[i] >= '0' && raw[i] <= '9' {
		idig += 1
		i += 1
	}
	fdig := 0
	if i < n {
		if raw[i] != '.' {
			return 0, 0, false
		}
		i += 1
		for i < n && raw[i] >= '0' && raw[i] <= '9' {
			fdig += 1
			i += 1
		}
	}
	if i != n || idig > 76 || fdig > 76 || idig + fdig > 76 {
		return 0, 0, false
	}
	return u8(idig), u8(fdig), true
}

@(private = "file", cold, require_results)
columnar_merge_decimal :: #force_no_inline proc(
	doc: ^tape.Document,
	src: []u8,
	at: tape.Node_Index,
	t: tape.Node,
	is_dsv: bool,
	dst: ^Columnar_Node,
) -> (handled: bool, err: Error) {
	if dst.seen && !dst.dec_seen && dst.num == .Float {
		// Already widened to approximate float64; keep widening as normal number.
		return false, nil
	}
	raw: []u8
	num_buf: [64]u8 = ---
	if doc.format != nil && .Binary in doc.format.caps && (t.spelling & tape.BINARY_NUM_TEXT != 0) {
		raw = tape.span_bytes(doc, t.lo, t.n)
	} else {
		ds, dok := tape.node_text(doc, t, num_buf[:])
		if !dok {
			dst.dec_seen = false
			return false, nil
		}
		raw = transmute([]u8)ds
	}
	idig, fdig, dok := columnar_measure_decimal(raw)
	if !dok {
		dst.dec_seen = false
		return false, nil
	}
	prev_idig := dst.dec_int_digits
	prev_fdig := dst.dec_scale
	if dst.seen && !dst.dec_seen {
		// Earlier non-decimal integer values exist in this column; reserve full 64-bit integer width.
		prev_idig = 20 if dst.num == .Uint else 19
		prev_fdig = 0
	}
	new_idig := max(prev_idig, idig)
	new_fdig := max(prev_fdig, fdig)
	if int(new_idig) + int(new_fdig) > 76 {
		dst.dec_seen = false
		return false, nil
	}
	dst.dec_seen = true
	dst.dec_int_digits = new_idig
	dst.dec_scale = new_fdig
	dst.num = .Float
	dst.kind = .Double
	dst.seen = true
	_ = src
	_ = at
	_ = is_dsv
	return true, nil
}

@(private = "file", require_results)
columnar_merge_number :: #force_inline proc(
	doc: ^tape.Document,
	src: []u8,
	at: tape.Node_Index,
	t: tape.Node,
	fast_text_num: bool,
	preserve_decimal: bool,
	is_dsv: bool,
	dst: ^Columnar_Node,
) -> Error {
	cur := dst.num
	if intrinsics.expect(cur == .None && dst.seen, false) {
		if is_dsv && dst.kind != .Binary {
			dsv_widen_utf8(dst)
			return nil
		}
		return Refused{at, .No_Spelling}
	}
	if preserve_decimal {
		is_bin_dec := doc.format != nil && .Binary in doc.format.caps && (t.spelling & tape.BINARY_NUM_TEXT != 0)
		if intrinsics.expect(dst.dec_seen || is_bin_dec, false) {
			if handled, derr := columnar_merge_decimal(doc, src, at, t, is_dsv, dst); handled || derr != nil {
				return derr
			}
		}
	}
	next, ok := tape.widen_number_node(cur, doc, src, at, t, fast_text_num)
	if intrinsics.expect(!ok, false) {
		if is_dsv && dst.kind != .Binary {
			dsv_widen_utf8(dst)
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
	preserve_decimal: bool,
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
				dsv_widen_utf8(dst)
			} else {
				return true, Refused{at, .No_Spelling}
			}
		}
		return true, nil
	case .Number:
		return true, columnar_merge_number(doc, src, at, t, fast_text_num, preserve_decimal, is_dsv, dst)
	case .String, .Plain:
		if !dst.seen {
			dst.kind, dst.seen = .Utf8, true
			if .Dates in doc.flags {
				di, derr := columnar_node_date_kind(doc, at, text_scratch)
				if derr != nil {
					return true, derr
				}
				if di.kind != .None {
					dst.date_kind, dst.time_utc, dst.has_nanos, dst.ns_overflow = di.kind, di.time_utc, di.has_nanos, di.ns_overflow
				}
			}
		} else if dst.kind != .Utf8 {
			if is_dsv && dst.kind != .Binary {
				dsv_widen_utf8(dst)
			} else {
				return true, Refused{at, .No_Spelling}
			}
		} else if dst.date_kind != .None {
			if .Dates not_in doc.flags {
				dst.date_kind, dst.time_utc, dst.has_nanos, dst.ns_overflow = .None, false, false, false
			} else {
				di, derr := columnar_node_date_kind(doc, at, text_scratch)
				if derr != nil {
					return true, derr
				}
				dst.has_nanos |= di.has_nanos
				dst.ns_overflow |= di.ns_overflow
				if di.kind != dst.date_kind || (check_time_utc && di.kind == .Local_Time && di.time_utc != dst.time_utc) || (dst.has_nanos && dst.ns_overflow) {
					dst.date_kind, dst.time_utc, dst.has_nanos, dst.ns_overflow = .None, false, false, false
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
	frame: Columnar_Infer_Frame
	#partial switch t.kind {
	case .Array:
		step := cfg.list_depth_step if cfg.list_depth_step > 0 else 1
		if step > 1 && depth + step > cfg.max_depth {
			return Refused{at, cfg.depth_refusal}
		}
		if !dst.seen {
			dst.kind, dst.seen = .List, true
			if dst.elem == nil {
				dst.elem = columnar_node_alloc(cfg.elem_name, false, a) or_return
			}
		} else if dst.kind != .List {
			return Refused{at, .No_Spelling}
		}
		frame = {dst = dst.elem, depth = depth + step}
	case .Object:
		if !dst.seen {
			dst.kind, dst.seen, dst.first_at = .Struct, true, at
		} else if dst.kind != .Struct {
			return Refused{at, .No_Spelling}
		}
		frame = {dst = dst, is_obj = true, depth = depth + 1}
	case:
		return Refused{at, .No_Spelling}
	}
	if intrinsics.expect(t.spelling & tape.CONTAINER_PARTIAL != 0, false) {
		return Refused{at, .Partial}
	}
	c, p, cerr := tape.children(r, at, a)
	if cerr != nil { return cerr }
	if p != .Found { return Refused{at, .Partial} }
	if frame.is_obj {
		visit_seq^ += 1
		dst.non_null_count += 1
		frame.cur_visit = visit_seq^
	}
	frame.iter = c
	if _, aerr := append(stack, frame); aerr != nil {
		tape.destroy_children(&c)
		return aerr
	}
	return nil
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
	preserve_dec := cfg.preserve_decimal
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
			if handled, serr := columnar_merge_scalar(doc, src, val, vt, target, fast_text_num, check_utc, preserve_dec, is_dsv, text_scratch); handled {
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
	is_dsv := tape.doc_dsv_text_coerce(doc)
	if cfg.start_depth <= cfg.max_depth {
		if handled, serr := columnar_merge_scalar(doc, doc.src, at, t0, dst, fast_text_num, cfg.check_time_utc, cfg.preserve_decimal, is_dsv, text_scratch); handled {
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
	is_dsv := tape.doc_dsv_text_coerce(doc)
	dups_policy := tape.read_dups(doc.format, .Default)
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
				if handled, serr := columnar_merge_scalar(doc, doc.src, val, vt, col, fast_text_num, cfg.check_time_utc, cfg.preserve_decimal, is_dsv, text_scratch); handled {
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

// Decodes `tab_keys` into `root.children`. On non-OOM decode failure, destroys & clears `root.children` and sets `fell_back = true`.
@(require_results)
columnar_decode_tab_cols :: proc(
	doc: ^tape.Document,
	tab_keys: []tape.Node,
	root: ^Columnar_Node,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (fell_back: bool, err: runtime.Allocator_Error) {
	for htok in tab_keys {
		hname, st := tape.decode_text_into(doc, htok, text_scratch)
		if st == .Out_Of_Memory { return false, .Out_Of_Memory }
		if st != .Ok {
			for c in root.children { columnar_node_destroy(c, a) }
			clear(&root.children)
			return true, nil
		}
		nf := columnar_node_alloc(hname, false, a) or_return
		if _, perr := append(&root.children, nf); perr != nil {
			columnar_node_destroy(nf, a)
			return false, perr
		}
	}
	return false, nil
}

// Infers column types across ragged `Tabular_Ext` rows into `root.children` (shared by Arrow and Parquet).
// Returns `fell_back = true` (after destroying & clearing `root.children`) when a header key cannot be decoded
// or a row cell holds a non-empty nested container under `cfg.nested != .Stop`.
@(require_results)
columnar_infer_tabular_rows :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	tab_keys: []tape.Node,
	root: ^Columnar_Node,
	fast_text_num: bool,
	cfg: Columnar_Infer_Config,
	visit_seq: ^u64,
	stack: ^[dynamic]Columnar_Infer_Frame,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (has_nested: bool, fell_back: bool, err: Error) {
	if fb, derr := columnar_decode_tab_cols(doc, tab_keys, root, text_scratch, a); derr != nil {
		return false, false, derr
	} else if fb {
		return false, true, nil
	}
	ncols := len(tab_keys)
	if len(rows) == 0 {
		return false, false, nil
	}

	is_dsv := tape.doc_dsv_text_coerce(doc)
	nodes := raw_data(doc.nodes)
	src := doc.src
	cols_p := raw_data(root.children)
	r := tape.Reader{doc = doc}
	max_cells := 0
	#no_bounds_check for row_at in rows {
		rn := nodes[row_at]
		if rn.kind != .Object {
			return false, false, Refused{row_at, .Not_A_Table}
		}
		if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
			return false, false, Refused{row_at, .Partial}
		}
		raw_cells := u64(rn.n) - 1 if rn.n > 0 else 0
		cells := int(min(raw_cells, u64(ncols)))
		if cells > max_cells {
			max_cells = cells
		}
		for j in 0 ..< cells {
			val := row_at + 1 + tape.Node_Index(j)
			vt := nodes[val]
			if cfg.nested == .Stop {
				handled, serr := columnar_merge_scalar(doc, src, val, vt, cols_p[j], fast_text_num, cfg.check_time_utc, cfg.preserve_decimal, is_dsv, text_scratch)
				if handled {
					if serr != nil { return false, false, serr }
					continue
				}
				if vt.kind == .Array || vt.kind == .Object {
					return true, false, nil
				}
				return false, false, Refused{val, .Not_A_Table}
			}
			if vt.kind >= .Array && vt.n > 1 {
				for c in root.children { columnar_node_destroy(c, a) }
				clear(&root.children)
				return false, true, nil
			}
			columnar_merge_value(doc, r, val, cols_p[j], fast_text_num, cfg, visit_seq, stack, text_scratch, a) or_return
		}
		for j in cells ..< ncols {
			cols_p[j].nullable = true
		}
	}
	if max_cells < ncols {
		for j in max_cells ..< ncols {
			columnar_node_destroy(root.children[j], a)
		}
		resize(&root.children, max_cells)
	}
	return false, false, nil
}

// Builds a positional column map from `items` to `tab_keys` decoding each header key at most once.
// Uses a `map[string]int` when `len(items) > 16 || len(tab_keys) > 16` to avoid O(ncols * nkeys) scans.
@(require_results)
build_tab_col_map :: proc(
	doc: ^tape.Document,
	tab_keys: []tape.Node,
	items: []$T,
	$get_name: proc "contextless" (item: ^T) -> string,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (tmap: []int, matched: int, ok: bool, err: Error) {
	Span :: struct { off, n: int }
	merr: runtime.Allocator_Error
	tmap, merr = make([]int, len(items), a)
	if merr != nil { return nil, 0, false, merr }
	defer if !ok { delete(tmap, a) }
	decoded := make([dynamic]u8, 0, len(tab_keys) * 12, a) or_return
	defer delete(decoded)
	spans := make([]Span, len(tab_keys), a) or_return
	defer delete(spans, a)
	for htok, hi in tab_keys {
		hname, st := tape.decode_text_into(doc, htok, text_scratch)
		if st == .Out_Of_Memory { return nil, 0, false, runtime.Allocator_Error.Out_Of_Memory }
		if st != .Ok { return nil, 0, false, nil }
		spans[hi] = {len(decoded), len(hname)}
		append(&decoded, ..transmute([]u8)hname) or_return
	}
	db := decoded[:]
	if len(items) > 16 || len(tab_keys) > 16 {
		kmap: map[string]int
		kmap.allocator = a
		defer delete(kmap)
		reserve(&kmap, len(tab_keys)) or_return
		for sp, hi in spans {
			if name := string(db[sp.off:][:sp.n]); name not_in kmap { kmap[name] = hi }
		}
		for &it, ci in items {
			if hi, found := kmap[get_name(&it)]; found { tmap[ci] = hi; matched += 1 } else { tmap[ci] = -1 }
		}
	} else {
		for &it, ci in items {
			want := get_name(&it)
			tmap[ci] = -1
			for sp, hi in spans {
				if string(db[sp.off:][:sp.n]) == want { tmap[ci] = hi; matched += 1; break }
			}
		}
	}
	ok = true
	return
}

// Whether `rows[start:end]` is a contiguous uniform fixed-stride slice of `tab_tbl`.
@(require_results)
is_uniform_tab_rows :: proc "contextless" (
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	start, end: int,
	has_tab: bool,
	tab_tbl: ^tape.Table,
	tab_stride: tape.Node_Index,
) -> bool {
	if !has_tab || start >= end {
		return false
	}
	expected := tab_tbl.first_row + tape.Node_Index(start) * tab_stride
	nodes := raw_data(doc.nodes)
	#no_bounds_check for ri in start ..< end {
		row_at := rows[ri]
		if row_at != expected || tape.Node_Index(nodes[row_at].n) != tab_stride {
			return false
		}
		expected += tab_stride
	}
	return true
}

// Marks any struct child that appeared in fewer than `parent.non_null_count` instances as nullable (iterative).
@(require_results)
columnar_finalize_nullability :: proc(root: ^Columnar_Node, work: ^[dynamic]^Columnar_Node) -> runtime.Allocator_Error {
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
	grouped: Grouped_Doc
	eff_doc, eff_root, gerr := group_doc_enter(&grouped, doc, root, a)
	if gerr != nil {
		return false, gerr
	}
	defer destroy_grouped_doc(&grouped, a)
	rn := eff_doc.nodes[eff_root]
	if rn.role != .Value || (rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0) {
		return false, nil
	}
	one_row := [1]tape.Node_Index{eff_root}
	rows: []tape.Node_Index
	if rn.kind == .Object {
		rows = one_row[:]
	} else if rn.kind == .Array {
		if rerr := collect_table_rows_into(&acc.rows_buf, eff_doc, eff_root, a); rerr != nil {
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
		eff_doc, rows, &acc.root, &acc.row_vals, &acc.rows_seen,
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
