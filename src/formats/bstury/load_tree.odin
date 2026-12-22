package bstury

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Single-pass preorder tree decoder: validates UTF-8 once per text stream via `kernel.utf8_valid`
// (reusing its `ascii` result directly), supports zero-copy borrowing from uncompressed `.bstury`
// buffers, caches the active container frame in registers, and builds `tape.Node[]` + `counts[]`
// valid by construction.

@(private)
Tree_Streams :: struct {
	dict_raw:    []u8,
	strings_raw: []u8,
	bytes_raw:   []u8,
	nums_raw:    []u8,
	tree_raw:    []u8,
	// File-relative offsets used in `borrow = true` mode.
	dict_off:    u64,
	strings_off: u64,
	bytes_off:   u64,
	nums_off:    u64,
}

@(private = "file")
Open_Frame :: struct {
	node_idx: u32,
	rem:      u32,
	is_obj:   bool,
}

// Populates pre-built `tape.Node` entries from a validated UTF-8 dict buffer, checking codepoint boundaries when `!all_ascii`.
@(private)
fill_dict_nodes :: proc "contextless" (
	dst: []tape.Node, db: []u8, db_lo: u64, all_ascii: bool,
	kind: tape.Kind, role: tape.Role, extra_sp: u16,
) -> Error #no_bounds_check {
	dcur := db_lo
	if all_ascii {
		sp := tape.SPELLING_ASCII | extra_sp
		for i in 0 ..< len(dst) {
			nl := dst[i].n
			dst[i] = {lo = dcur, n = nl, kind = kind, role = role, spelling = sp}
			dcur += u64(nl)
		}
		return {}
	}
	bcur := 0
	dend := u64(len(db))
	for i in 0 ..< len(dst) {
		n := int(dst[i].n)
		if !utf8_boundary_ok(db, u64(bcur + n), dend) {
			return ierr(.Bad_Utf8, "dict utf8 boundary")
		}
		a := tape.SPELLING_ASCII if kernel.ascii_prefix(db[bcur : bcur + n]) == n else u16(0)
		dst[i] = {lo = dcur, n = u32(n), kind = kind, role = role, spelling = a | extra_sp}
		dcur += u64(n)
		bcur += n
	}
	return {}
}

// Shared `STREAM_DICT` parser/validator for both `load_tree` and `scan_tree`.
// When `inline_nodes` is non-empty and `dcount <= len(inline_nodes)`, populates `inline_nodes[:dcount]`
// with `nodes_heap = false`; otherwise allocates an exact slice with `nodes_heap = true`.
@(private)
decode_tree_dict :: #force_inline proc(
	dict_raw: []u8,
	dict_off: u64,
	doc_src: []u8,
	src_cur: ^u64,
	borrow: bool,
	lim: Load_Limits,
	inline_nodes: []tape.Node,
	allocator: runtime.Allocator,
	$VALIDATE: bool,
) -> (dict_nodes: []tape.Node, dict_bytes: []u8, dict_count: u32, nodes_heap: bool, err: Error) #no_bounds_check {
	if len(dict_raw) == 0 {
		return nil, nil, 0, false, {}
	}
	if len(dict_raw) < 4 {
		return nil, nil, 0, false, ierr(.Bad_Stream, "dict truncated")
	}
	dcount := get_u32(dict_raw, 0)
	if dcount > lim.max_dict_entries {
		return nil, nil, 0, false, limit_err(.Nodes, "dict_entries")
	}
	// Every dict entry has at least 1 varint length byte; check before allocating.
	if u64(dcount) > u64(len(dict_raw) - 4) {
		return nil, nil, 0, false, ierr(.Bad_Stream, "dict count exceeds stream")
	}
	if dcount == 0 {
		if len(dict_raw) != 4 {
			return nil, nil, 0, false, ierr(.Bad_Stream, "empty dict trailing")
		}
		return nil, nil, 0, false, {}
	}
	when !VALIDATE {
		if len(inline_nodes) > 0 && int(dcount) <= len(inline_nodes) {
			dict_nodes = inline_nodes[:int(dcount)]
		} else {
			raw_dn, derr := tape.alloc_exact(int(dcount) * size_of(tape.Node), align_of(tape.Node), allocator)
			if derr != nil {
				return nil, nil, 0, false, ierr(.Out_Of_Memory, "dict nodes")
			}
			dict_nodes = ([^]tape.Node)(raw_data(raw_dn))[:int(dcount)]
			nodes_heap = true
		}
	}
	pos := 4
	total_b := u64(0)
	for i in 0 ..< int(dcount) {
		l, ok := read_uvarint(dict_raw, &pos)
		if !ok || l > u64(max(u32)) {
			when !VALIDATE { if nodes_heap { delete(dict_nodes, allocator) } }
			return nil, nil, 0, false, ierr(.Bad_Stream, "dict len")
		}
		when !VALIDATE {
			dict_nodes[i].n = u32(l)
		} else {
			_ = i
		}
		if l > u64(len(dict_raw) - pos) || total_b > u64(len(dict_raw) - pos) - l {
			when !VALIDATE { if nodes_heap { delete(dict_nodes, allocator) } }
			return nil, nil, 0, false, ierr(.Bad_Stream, "dict bytes bounds")
		}
		total_b += l
	}
	if u64(len(dict_raw) - pos) != total_b {
		when !VALIDATE { if nodes_heap { delete(dict_nodes, allocator) } }
		return nil, nil, 0, false, ierr(.Bad_Stream, "dict payload mismatch")
	}
	dict_bytes = dict_raw[pos:]
	valid, dict_ascii := kernel.utf8_valid(dict_bytes)
	if !valid {
		when !VALIDATE { if nodes_heap { delete(dict_nodes, allocator) } }
		return nil, nil, 0, false, ierr(.Bad_Utf8, "dict invalid utf8")
	}
	when !VALIDATE {
		dict_base: u64
		if borrow {
			dict_base = dict_off + u64(pos)
		} else {
			if total_b > u64(len(doc_src)) - src_cur^ {
				if nodes_heap { delete(dict_nodes, allocator) }
				return nil, nil, 0, false, ierr(.Bad_Stream, "dict arena overflow")
			}
			if total_b > 0 {
				copy(doc_src[int(src_cur^):], dict_bytes)
			}
			dict_base = src_cur^
			src_cur^ += total_b
		}
		if ferr := fill_dict_nodes(dict_nodes, dict_bytes, dict_base, dict_ascii, .String, .Key, 0); ferr.kind != .None {
			if nodes_heap { delete(dict_nodes, allocator) }
			return nil, nil, 0, false, ferr
		}
	} else {
		if !dict_ascii {
			vp := 4
			bcur := u64(0)
			for _ in 0 ..< int(dcount) {
				l, _ := read_uvarint(dict_raw, &vp)
				bcur += l
				if !utf8_boundary_ok(dict_bytes, bcur, total_b) {
					return nil, nil, 0, false, ierr(.Bad_Utf8, "dict utf8 boundary")
				}
			}
		}
	}
	return dict_nodes, dict_bytes, dcount, nodes_heap, {}
}

@(private)
decode_tree_streams :: proc(
	st: Tree_Streams,
	node_count: u32,
	count_overflow: u32,
	doc_flags: u32,
	doc_src: []u8,
	borrow: bool,
	lim: Load_Limits,
	allocator: runtime.Allocator,
	validate_only := false,
) -> (nodes: []tape.Node, counts: []tape.Child_Count, src_end: u64, err: Error) {
	if validate_only {
		return decode_tree_streams_impl(st, node_count, count_overflow, doc_flags, doc_src, borrow, lim, allocator, true)
	}
	return decode_tree_streams_impl(st, node_count, count_overflow, doc_flags, doc_src, borrow, lim, allocator, false)
}

@(private = "file")
decode_tree_streams_impl :: proc(
	st: Tree_Streams,
	node_count: u32,
	count_overflow: u32,
	doc_flags: u32,
	doc_src: []u8,
	borrow: bool,
	lim: Load_Limits,
	allocator: runtime.Allocator,
	$VALIDATE: bool,
) -> (nodes: []tape.Node, counts: []tape.Child_Count, src_end: u64, err: Error) #no_bounds_check {
	if node_count == 0 {
		return nil, nil, 0, ierr(.Bad_Stream, "zero node_count")
	}
	if node_count > lim.max_nodes {
		return nil, nil, 0, limit_err(.Nodes, "node_count")
	}
	// Every tree node consumes at least 1 opcode byte in `tree_raw`; verify before allocating `nodes`.
	if u64(node_count) > u64(len(st.tree_raw)) {
		return nil, nil, 0, ierr(.Bad_Stream, "node_count exceeds tree bytes")
	}
	if count_overflow > node_count {
		return nil, nil, 0, ierr(.Bad_Stream, "count_overflow exceeds node_count")
	}

	allow_dates := doc_flags & DOC_FLAG_DATES != 0
	allow_tmpls := doc_flags & DOC_FLAG_TEMPLATES != 0
	src_cap := u64(len(doc_src))
	src_cur := u64(0)

	// 1. Decode STREAM_DICT into pre-built `.Key` `tape.Node`s (single SIMD UTF-8 + ASCII pass).
	dict_nodes: []tape.Node
	dict_bytes: []u8
	dict_count_val: u32
	dict_nodes_heap: bool
	dict_err: Error
	defer when !VALIDATE {
		if dict_nodes_heap { delete(dict_nodes, allocator) }
	}
	dict_nodes, dict_bytes, dict_count_val, dict_nodes_heap, dict_err = decode_tree_dict(
		st.dict_raw, st.dict_off, doc_src, &src_cur, borrow, lim, nil, allocator, VALIDATE,
	)
	if dict_err.kind != .None {
		return nil, nil, 0, dict_err
	}
	_ = dict_bytes

	// 2. Validate STREAM_STRINGS (single SIMD UTF-8 + ASCII pass).
	str_cur: u64
	str_base: u64
	str_all_ascii := true
	if len(st.strings_raw) > 0 {
		valid, is_ascii := kernel.utf8_valid(st.strings_raw)
		if !valid {
			return nil, nil, 0, ierr(.Bad_Utf8, "strings invalid utf8")
		}
		str_all_ascii = is_ascii
		if VALIDATE {
			str_cur = 0
		} else if borrow {
			str_cur = st.strings_off
		} else {
			slen := u64(len(st.strings_raw))
			if slen > src_cap - src_cur {
				return nil, nil, 0, ierr(.Bad_Stream, "strings arena overflow")
			}
			str_cur = src_cur
			copy(doc_src[int(src_cur):], st.strings_raw)
			src_cur += slen
		}
		str_base = str_cur
	}
	str_end := str_cur + u64(len(st.strings_raw))
	_ = str_base

	// 3. STREAM_BYTES (arbitrary raw bytes, no UTF-8 check).
	bin_cur: u64
	if len(st.bytes_raw) > 0 {
		if VALIDATE {
			bin_cur = 0
		} else if borrow {
			bin_cur = st.bytes_off
		} else {
			blen := u64(len(st.bytes_raw))
			if blen > src_cap - src_cur {
				return nil, nil, 0, ierr(.Bad_Stream, "bytes arena overflow")
			}
			bin_cur = src_cur
			copy(doc_src[int(src_cur):], st.bytes_raw)
			src_cur += blen
		}
	}
	bin_end := bin_cur + u64(len(st.bytes_raw))

	// 4. STREAM_NUMS (8-byte aligned when non-empty).
	num_cur: u64
	if len(st.nums_raw) > 0 {
		if VALIDATE {
			num_cur = 0
		} else if borrow {
			num_cur = st.nums_off
		} else {
			next := pad8(src_cur)
			nlen := u64(len(st.nums_raw))
			if next > src_cap || nlen > src_cap - next {
				return nil, nil, 0, ierr(.Bad_Stream, "nums arena overflow")
			}
			if next > src_cur {
				runtime.mem_zero(raw_data(doc_src)[int(src_cur):], int(next - src_cur))
			}
			num_cur = next
			copy(doc_src[int(next):], st.nums_raw)
			src_cur = next + nlen
		}
	}
	num_end := num_cur + u64(len(st.nums_raw))

	// 5. Allocate exact `nodes` (unzeroed, every slot written below) and `counts`.
	alloc_nodes: []tape.Node
	alloc_counts: []tape.Child_Count
	when !VALIDATE {
		raw_nodes, nerr := tape.alloc_exact(int(node_count) * size_of(tape.Node), align_of(tape.Node), allocator)
		if nerr != nil {
			return nil, nil, 0, ierr(.Out_Of_Memory, "nodes")
		}
		alloc_nodes = ([^]tape.Node)(raw_data(raw_nodes))[:int(node_count)]
		nodes = alloc_nodes
		defer if err.kind != .None {
			delete(alloc_nodes, allocator)
			if len(alloc_counts) > 0 { delete(alloc_counts, allocator) }
		}

		if count_overflow > 0 {
			cs, cerr := make([]tape.Child_Count, int(count_overflow), allocator)
			if cerr != nil {
				return nil, nil, 0, ierr(.Out_Of_Memory, "counts")
			}
			alloc_counts = cs
			counts = cs
		}
	}

	num_text_src := st.strings_raw if VALIDATE else doc_src
	num_text_base := u64(0)
	werr: Error
	if str_all_ascii {
		werr = decode_tree_walk(
			st.tree_raw, node_count, count_overflow, allow_dates, allow_tmpls,
			num_text_src, num_text_base, dict_nodes, dict_count_val,
			str_cur, str_end, bin_cur, bin_end, num_cur, num_end,
			alloc_nodes, alloc_counts, lim.max_depth, allocator,
			VALIDATE, false,
		)
	} else {
		werr = decode_tree_walk(
			st.tree_raw, node_count, count_overflow, allow_dates, allow_tmpls,
			num_text_src, num_text_base, dict_nodes, dict_count_val,
			str_cur, str_end, bin_cur, bin_end, num_cur, num_end,
			alloc_nodes, alloc_counts, lim.max_depth, allocator,
			VALIDATE, true,
		)
	}
	if werr.kind != .None {
		return nil, nil, 0, werr
	}
	return alloc_nodes, alloc_counts, src_cur, {}
}

// Inner preorder tree loop specialized on `$CHECK_UTF8` so all-ASCII string streams skip boundary checks completely.
@(private = "file")
decode_tree_walk :: #force_no_inline proc(
	tree: []u8,
	node_count, count_overflow: u32,
	allow_dates, allow_tmpls: bool,
	num_text_src: []u8,
	num_text_base: u64,
	dict_nodes: []tape.Node,
	dict_n: u32,
	str_cur_in, str_end: u64,
	bin_cur_in, bin_end: u64,
	num_cur_in, num_end: u64,
	alloc_nodes: []tape.Node,
	alloc_counts: []tape.Child_Count,
	max_depth: u32,
	allocator: runtime.Allocator,
	$VALIDATE: bool,
	$CHECK_UTF8: bool,
) -> Error #no_bounds_check {
	stack_inline: [64]Open_Frame = ---
	stack_heap: [dynamic]Open_Frame
	stack_heap.allocator = allocator
	defer delete(stack_heap)

	str_cur := str_cur_in
	bin_cur := bin_cur_in
	num_cur := num_cur_in
	str_ascii_flag := u16(0) if CHECK_UTF8 else tape.SPELLING_ASCII
	sp := 0 // number of open containers INCLUDING the active register-cached frame (0 = root)
	cur_node := u32(0)
	cur_rem := u32(0)
	cur_is_obj := false
	cur_want_key := false
	tlen := len(tree)
	pos := 0
	ni := u32(0)
	ci := u32(0)
	dict_p := raw_data(dict_nodes)
	nodes_p := raw_data(alloc_nodes)
	when VALIDATE { _, _ = dict_p, nodes_p }

	for {
		// Fused key + value decode inside open `.Object`s: decodes the key and falls straight into its value
		// in a single iteration, halving loop control overhead and eliminating redundant branches.
		if cur_want_key {
			if intrinsics.expect(pos >= tlen, false) {
				return ierr(.Bad_Stream, "tree truncated", u64(pos))
			}
			if intrinsics.expect(ni >= node_count, false) {
				return ierr(.Bad_Stream, "tree node overflow", u64(pos))
			}
			kop := tree[pos]
			pos += 1
			if intrinsics.expect(kop <= OP_KEY_DICT_MAX, true) {
				id := u32(kop)
				if intrinsics.expect(id >= dict_n, false) {
					return ierr(.Bad_Data, "key dict id", u64(pos))
				}
				when !VALIDATE { nodes_p[ni] = dict_p[id] }
			} else {
				switch kop {
				case OP_KEY_DICT_U16:
					if tlen - pos < 2 { return ierr(.Bad_Stream, "key u16", u64(pos)) }
					id := u32(get_u16(tree, pos))
					pos += 2
					if id >= dict_n { return ierr(.Bad_Data, "key dict id", u64(pos)) }
					when !VALIDATE { nodes_p[ni] = dict_p[id] }
				case OP_KEY_DICT_U32:
					if tlen - pos < 4 { return ierr(.Bad_Stream, "key u32", u64(pos)) }
					id := get_u32(tree, pos)
					pos += 4
					if id >= dict_n { return ierr(.Bad_Data, "key dict id", u64(pos)) }
					when !VALIDATE { nodes_p[ni] = dict_p[id] }
				case OP_KEY_STR_VAR, OP_KEY_PLAIN_VAR:
					l, ok := read_uvarint(tree, &pos)
					if !ok || l > u64(max(u32)) || l > str_end - str_cur {
						return ierr(.Bad_Stream, "key str", u64(pos))
					}
					when !VALIDATE {
						knd := tape.Kind.Plain if kop == OP_KEY_PLAIN_VAR else tape.Kind.String
						nodes_p[ni] = {lo = str_cur, n = u32(l), kind = knd, role = .Key, spelling = str_ascii_flag}
					}
					str_cur += l
					when CHECK_UTF8 {
						if !utf8_boundary_ok(num_text_src, str_cur - num_text_base, str_end - num_text_base) {
							return ierr(.Bad_Utf8, "key utf8 boundary", u64(pos))
						}
					}
				case OP_KEY_PLAIN_DICT:
					id, ok := read_uvarint(tree, &pos)
					if !ok || id >= u64(dict_n) { return ierr(.Bad_Data, "plain key dict", u64(pos)) }
					when !VALIDATE {
						tok := dict_p[int(id)]
						tok.kind = .Plain
						nodes_p[ni] = tok
					}
				case OP_KEY_TEXT_MARKER:
					when !VALIDATE {
						nodes_p[ni] = {lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY}
					}
				case OP_KEY_PLACED:
					col_idx, ok := read_uvarint(tree, &pos)
					if !ok || col_idx == 0 || col_idx > u64(max(u32)) {
						return ierr(.Bad_Data, "placed key", u64(pos))
					}
					when !VALIDATE {
						nodes_p[ni] = {lo = col_idx, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
					}
				case OP_KEY_TYPED:
					if pos >= tlen { return ierr(.Bad_Stream, "typed key", u64(pos)) }
					vop := tree[pos]
					pos += 1
					tok, tok_err := decode_scalar_op(vop, .Key, false, false, num_text_src, tree, &pos, dict_nodes, &str_cur, str_end, str_ascii_flag, &bin_cur, bin_end, &num_cur, num_end, VALIDATE, dict_n if VALIDATE else 0, num_text_base)
					if tok_err.kind != .None { return tok_err }
					when !VALIDATE { nodes_p[ni] = tok } else { _ = tok }
				case:
					return ierr(.Bad_Data, "expected key opcode", u64(pos - 1))
				}
			}
			ni += 1
			cur_want_key = false
		}

		if intrinsics.expect(pos >= tlen, false) {
			return ierr(.Bad_Stream, "tree truncated", u64(pos))
		}
		if intrinsics.expect(ni >= node_count, false) {
			return ierr(.Bad_Stream, "tree node overflow", u64(pos))
		}
		op := tree[pos]
		pos += 1

		// Value path: 1 range check for inline short strings (1..32 B), then single dense jump-table switch.
		if op >= OP_VAL_STR_LEN_LO && op <= OP_VAL_STR_LEN_HI {
			l := u64(op - OP_VAL_STR_LEN_LO) + 1
			if intrinsics.expect(l > str_end - str_cur, false) {
				return ierr(.Bad_Stream, "short str", u64(pos))
			}
			when !VALIDATE { nodes_p[ni] = {lo = str_cur, n = u32(l), kind = .String, role = .Value, spelling = str_ascii_flag} }
			str_cur += l
			when CHECK_UTF8 {
				if !utf8_boundary_ok(num_text_src, str_cur - num_text_base, str_end - num_text_base) {
					return ierr(.Bad_Utf8, "short str utf8 boundary", u64(pos))
				}
			}
			ni += 1
		} else {
			switch op {
			case OP_VAL_STR_VAR:
				l, ok := read_uvarint(tree, &pos)
				if intrinsics.expect(!ok || l > u64(max(u32)) || l > str_end - str_cur, false) {
					return ierr(.Bad_Stream, "str var", u64(pos))
				}
				when !VALIDATE { nodes_p[ni] = {lo = str_cur, n = u32(l), kind = .String, role = .Value, spelling = str_ascii_flag} }
				str_cur += l
				when CHECK_UTF8 {
					if !utf8_boundary_ok(num_text_src, str_cur - num_text_base, str_end - num_text_base) {
						return ierr(.Bad_Utf8, "str utf8 boundary", u64(pos))
					}
				}
				ni += 1
			case OP_VAL_STR_DICT_U8:
				if intrinsics.expect(pos >= tlen, false) { return ierr(.Bad_Stream, "str dict u8", u64(pos)) }
				id := u32(tree[pos])
				pos += 1
				if intrinsics.expect(id >= dict_n, false) { return ierr(.Bad_Data, "str dict id", u64(pos)) }
				when !VALIDATE {
					tok := dict_p[id]
					tok.role = .Value
					nodes_p[ni] = tok
				}
				ni += 1
			case OP_VAL_I32:
				if intrinsics.expect(num_end - num_cur < 4, false) { return ierr(.Bad_Stream, "i32", u64(pos)) }
				when !VALIDATE { nodes_p[ni] = {lo = num_cur, n = 4, kind = .Number, role = .Value, spelling = NUM_I32} }
				num_cur += 4
				ni += 1
			case OP_VAL_F64:
				if intrinsics.expect(num_end - num_cur < 8, false) { return ierr(.Bad_Stream, "f64", u64(pos)) }
				when !VALIDATE { nodes_p[ni] = {lo = num_cur, n = 8, kind = .Number, role = .Value, spelling = NUM_F64} }
				num_cur += 8
				ni += 1
			case OP_VAL_F32:
				if intrinsics.expect(num_end - num_cur < 4, false) { return ierr(.Bad_Stream, "f32", u64(pos)) }
				when !VALIDATE { nodes_p[ni] = {lo = num_cur, n = 4, kind = .Number, role = .Value, spelling = NUM_F32} }
				num_cur += 4
				ni += 1
			case OP_VAL_I64:
				if intrinsics.expect(num_end - num_cur < 8, false) { return ierr(.Bad_Stream, "i64", u64(pos)) }
				when !VALIDATE { nodes_p[ni] = {lo = num_cur, n = 8, kind = .Number, role = .Value, spelling = NUM_I64} }
				num_cur += 8
				ni += 1
			case OP_VAL_NULL:
				when !VALIDATE { nodes_p[ni] = {kind = .Null, role = .Value} }
				ni += 1
			case OP_VAL_FALSE:
				when !VALIDATE { nodes_p[ni] = {kind = .False, role = .Value} }
				ni += 1
			case OP_VAL_TRUE:
				when !VALIDATE { nodes_p[ni] = {kind = .True, role = .Value} }
				ni += 1
			case OP_VAL_STR_EMPTY:
				when !VALIDATE { nodes_p[ni] = {lo = 0, n = 0, kind = .String, role = .Value, spelling = tape.SPELLING_ASCII} }
				ni += 1
			case OP_ARR_INLINE_LO ..= OP_OBJ_VAR:
				// Container open (`ARR_INLINE`, `ARR_VAR`, `OBJ_INLINE`, `OBJ_VAR`).
				is_obj := false
				child_count := u32(0)
				if op <= OP_ARR_INLINE_HI {
					child_count = u32(op - OP_ARR_INLINE_LO)
				} else if op == OP_ARR_VAR {
					cc, ok := read_uvarint(tree, &pos)
					if !ok || cc > u64(node_count) { return ierr(.Bad_Stream, "arr count", u64(pos)) }
					child_count = u32(cc)
				} else if op >= OP_OBJ_INLINE_LO && op <= OP_OBJ_INLINE_HI {
					is_obj = true
					child_count = u32(op - OP_OBJ_INLINE_LO)
				} else if op == OP_OBJ_VAR {
					is_obj = true
					cc, ok := read_uvarint(tree, &pos)
					if !ok || cc > u64(node_count) { return ierr(.Bad_Stream, "obj count", u64(pos)) }
					child_count = u32(cc)
				} else {
					return ierr(.Bad_Data, "unknown opcode", u64(pos - 1))
				}

				min_child_nodes := u64(child_count) * (2 if is_obj else 1)
				if min_child_nodes > u64(node_count - ni - 1) {
					return ierr(.Bad_Stream, "container child count exceeds nodes", u64(pos))
				}
				if child_count >= u32(tape.MAX_CHILDREN) {
					if ci >= count_overflow {
						return ierr(.Bad_Stream, "count_overflow mismatch", u64(pos))
					}
					when !VALIDATE { alloc_counts[ci] = {node = tape.Node_Index(ni), count = child_count} }
					ci += 1
				}
				open_idx := ni
				when !VALIDATE {
					sat := u16(min(child_count, u32(tape.MAX_CHILDREN)))
					knd := tape.Kind.Object if is_obj else tape.Kind.Array
					nodes_p[ni] = {lo = 0, n = 1, kind = knd, role = .Value, spelling = sat}
				}
				ni += 1

				if child_count > 0 {
					if u32(sp) >= max_depth {
						return limit_err(.Depth, "max_depth", u64(pos))
					}
					if sp > 0 {
						saved := Open_Frame{node_idx = cur_node, rem = cur_rem, is_obj = cur_is_obj}
						slot := sp - 1
						if slot < 64 {
							stack_inline[slot] = saved
						} else {
							if _, aerr := append(&stack_heap, saved); aerr != nil {
								return ierr(.Out_Of_Memory, "depth stack")
							}
						}
					}
					sp += 1
					cur_node = open_idx
					cur_rem = child_count
					cur_is_obj = is_obj
					cur_want_key = is_obj
					continue
				}
				// Empty container falls through to advance parent!
			case:
				tok, tok_err := decode_scalar_op(op, .Value, allow_dates, allow_tmpls, num_text_src, tree, &pos, dict_nodes, &str_cur, str_end, str_ascii_flag, &bin_cur, bin_end, &num_cur, num_end, VALIDATE, dict_n if VALIDATE else 0, num_text_base)
				if tok_err.kind != .None {
					return tok_err
				}
				when !VALIDATE { nodes_p[ni] = tok } else { _ = tok }
				ni += 1
			}
		}

		// Fast path: advance active container frame in registers.
		if intrinsics.expect(sp == 0, false) {
			break
		}
		cur_rem -= 1
		if intrinsics.expect(cur_rem > 0, true) {
			cur_want_key = cur_is_obj
			continue
		}
		// Close finished container(s) and pop parent frame(s).
		for {
			when !VALIDATE { nodes_p[cur_node].n = ni - cur_node }
			sp -= 1
			if sp == 0 {
				break
			}
			parent_slot := sp - 1
			pf: Open_Frame
			if parent_slot < 64 {
				pf = stack_inline[parent_slot]
			} else {
				pf = pop(&stack_heap)
			}
			cur_node = pf.node_idx
			cur_rem = pf.rem - 1
			cur_is_obj = pf.is_obj
			if cur_rem > 0 {
				cur_want_key = cur_is_obj
				break
			}
		}
		if sp == 0 {
			break
		}
	}

	if pos != tlen || ni != node_count || ci != count_overflow ||
	   str_cur != str_end || bin_cur != bin_end || num_cur != num_end {
		return ierr(.Bad_Stream, "tree trailing or unconsumed bytes")
	}
	return {}
}

// Decodes any scalar value opcode (shared by tree decoder and tabular `.Mixed` column decoder).
@(private)
decode_scalar_op :: #force_inline proc "contextless" (
	op: u8,
	role: tape.Role,
	allow_dates: bool,
	allow_tmpls: bool,
	doc_src: []u8,
	tree: []u8,
	pos: ^int,
	dict_nodes: []tape.Node,
	str_cur: ^u64, str_end: u64, str_ascii: u16,
	bin_cur: ^u64, bin_end: u64,
	num_cur: ^u64, num_end: u64,
	$VALIDATE: bool,
	dict_n_override: u32,
	str_base: u64,
) -> (tok: tape.Node, err: Error) #no_bounds_check {
	tlen := len(tree)
	dict_n := dict_n_override if VALIDATE else u32(len(dict_nodes))
	switch op {
	case OP_VAL_NULL:
		return {kind = .Null, role = role, spelling = tape.SPELLING_DECODE if role == .Key else 0}, {}
	case OP_VAL_FALSE:
		return {kind = .False, role = role, spelling = tape.SPELLING_DECODE if role == .Key else 0}, {}
	case OP_VAL_TRUE:
		return {kind = .True, role = role, spelling = tape.SPELLING_DECODE if role == .Key else 0}, {}
	case OP_VAL_I32:
		if num_end - num_cur^ < 4 { return {}, ierr(.Bad_Stream, "i32") }
		lo := num_cur^; num_cur^ += 4
		return {lo = lo, n = 4, kind = .Number, role = role, spelling = NUM_I32}, {}
	case OP_VAL_I64:
		if num_end - num_cur^ < 8 { return {}, ierr(.Bad_Stream, "i64") }
		lo := num_cur^; num_cur^ += 8
		return {lo = lo, n = 8, kind = .Number, role = role, spelling = NUM_I64}, {}
	case OP_VAL_U64:
		if num_end - num_cur^ < 8 { return {}, ierr(.Bad_Stream, "u64") }
		lo := num_cur^; num_cur^ += 8
		return {lo = lo, n = 8, kind = .Number, role = role, spelling = NUM_U64}, {}
	case OP_VAL_F32:
		if num_end - num_cur^ < 4 { return {}, ierr(.Bad_Stream, "f32") }
		lo := num_cur^; num_cur^ += 4
		return {lo = lo, n = 4, kind = .Number, role = role, spelling = NUM_F32}, {}
	case OP_VAL_F64:
		if num_end - num_cur^ < 8 { return {}, ierr(.Bad_Stream, "f64") }
		lo := num_cur^; num_cur^ += 8
		return {lo = lo, n = 8, kind = .Number, role = role, spelling = NUM_F64}, {}
	case OP_VAL_NUM_TEXT:
		l, ok := read_uvarint(tree, pos)
		if !ok || l == 0 || l > u64(max(u32)) || l > str_end - str_cur^ {
			return {}, ierr(.Bad_Stream, "num text")
		}
		lo := str_cur^; str_cur^ += l
		// Strictly validate RFC 8259 decimal syntax to prevent raw token injection into text writers.
		if !tape.is_json_number(doc_src[(lo - str_base) if VALIDATE else lo:][:l]) {
			return {}, ierr(.Bad_Data, "invalid num text")
		}
		return {lo = lo, n = u32(l), kind = .Number, role = role, spelling = NUM_TEXT | tape.BINARY_NUM_TEXT}, {}
	case OP_VAL_BYTES:
		l, ok := read_uvarint(tree, pos)
		if !ok || l > u64(max(u32)) || l > bin_end - bin_cur^ { return {}, ierr(.Bad_Stream, "bytes") }
		lo := bin_cur^; bin_cur^ += l
		return {lo = lo, n = u32(l), kind = .Bytes, role = role, spelling = tape.SPELLING_DECODE if role == .Key else 0}, {}
	case OP_VAL_STR_EMPTY:
		return {lo = 0, n = 0, kind = .String, role = role, spelling = tape.SPELLING_ASCII}, {}
	case OP_VAL_STR_DICT_U8:
		if pos^ >= tlen { return {}, ierr(.Bad_Stream, "str dict u8") }
		id := u32(tree[pos^]); pos^ += 1
		if id >= dict_n { return {}, ierr(.Bad_Data, "str dict id") }
		when VALIDATE { return {}, {} }
		n := dict_nodes[id]; n.role = role
		return n, {}
	case OP_VAL_STR_DICT_U16:
		if tlen - pos^ < 2 { return {}, ierr(.Bad_Stream, "str dict u16") }
		id := u32(get_u16(tree, pos^)); pos^ += 2
		if id >= dict_n { return {}, ierr(.Bad_Data, "str dict id") }
		when VALIDATE { return {}, {} }
		n := dict_nodes[id]; n.role = role
		return n, {}
	case OP_VAL_STR_DICT_U32:
		if tlen - pos^ < 4 { return {}, ierr(.Bad_Stream, "str dict u32") }
		id := get_u32(tree, pos^); pos^ += 4
		if id >= dict_n { return {}, ierr(.Bad_Data, "str dict id") }
		when VALIDATE { return {}, {} }
		n := dict_nodes[id]; n.role = role
		return n, {}
	case OP_VAL_STR_VAR:
		l, ok := read_uvarint(tree, pos)
		if !ok || l > u64(max(u32)) || l > str_end - str_cur^ { return {}, ierr(.Bad_Stream, "str var") }
		lo := str_cur^; str_cur^ += l
		if str_ascii == 0 && !utf8_boundary_ok(doc_src, str_cur^ - str_base, str_end - str_base) {
			return {}, ierr(.Bad_Utf8, "str utf8 boundary")
		}
		return {lo = lo, n = u32(l), kind = .String, role = role, spelling = str_ascii}, {}
	case OP_VAL_STR_LEN_LO ..= OP_VAL_STR_LEN_HI:
		l := u64(op - OP_VAL_STR_LEN_LO) + 1
		if l > str_end - str_cur^ { return {}, ierr(.Bad_Stream, "str short") }
		lo := str_cur^; str_cur^ += l
		if str_ascii == 0 && !utf8_boundary_ok(doc_src, str_cur^ - str_base, str_end - str_base) {
			return {}, ierr(.Bad_Utf8, "str utf8 boundary")
		}
		return {lo = lo, n = u32(l), kind = .String, role = role, spelling = str_ascii}, {}
	case OP_VAL_DATE_LO ..= OP_VAL_DATE_HI:
		if !allow_dates { return {}, ierr(.Bad_Data, "date opcode without DOC_FLAG_DATES") }
		l, ok := read_uvarint(tree, pos)
		if !ok || l > u64(max(u32)) || l > str_end - str_cur^ { return {}, ierr(.Bad_Stream, "date str") }
		dk := tape.Date_Kind(u8(tape.Date_Kind.Datetime) + (op - OP_VAL_DATE_LO))
		lo := str_cur^; str_cur^ += l
		if str_ascii == 0 && !utf8_boundary_ok(doc_src, str_cur^ - str_base, str_end - str_base) {
			return {}, ierr(.Bad_Utf8, "date utf8 boundary")
		}
		return {lo = lo, n = u32(l), kind = .String, role = role, spelling = tape.date_bits(dk) | str_ascii}, {}
	case OP_VAL_STR_TMPL:
		if !allow_tmpls { return {}, ierr(.Bad_Data, "template opcode without DOC_FLAG_TEMPLATES") }
		l, ok := read_uvarint(tree, pos)
		if !ok || l > u64(max(u32)) || l > str_end - str_cur^ { return {}, ierr(.Bad_Stream, "template str") }
		lo := str_cur^; str_cur^ += l
		if str_ascii == 0 && !utf8_boundary_ok(doc_src, str_cur^ - str_base, str_end - str_base) {
			return {}, ierr(.Bad_Utf8, "template utf8 boundary")
		}
		return {lo = lo, n = u32(l), kind = .String, role = role, spelling = tape.SPELLING_TEMPLATE | str_ascii}, {}
	case OP_VAL_PLAIN_VAR:
		l, ok := read_uvarint(tree, pos)
		if !ok || l > u64(max(u32)) || l > str_end - str_cur^ { return {}, ierr(.Bad_Stream, "plain var") }
		lo := str_cur^; str_cur^ += l
		if str_ascii == 0 && !utf8_boundary_ok(doc_src, str_cur^ - str_base, str_end - str_base) {
			return {}, ierr(.Bad_Utf8, "plain utf8 boundary")
		}
		return {lo = lo, n = u32(l), kind = .Plain, role = role, spelling = str_ascii}, {}
	case OP_VAL_PLAIN_DICT:
		id, ok := read_uvarint(tree, pos)
		if !ok || id >= u64(dict_n) { return {}, ierr(.Bad_Data, "plain dict id") }
		when VALIDATE { return {}, {} }
		n := dict_nodes[int(id)]; n.kind = .Plain; n.role = role
		return n, {}
	}
	return {}, ierr(.Bad_Data, "unknown scalar opcode")
}
