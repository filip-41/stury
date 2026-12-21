package bstury

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Hot-path preorder loops for `STREAM_TREE` demand-driven scanning:
// - `decode_key_op`, `skip_scalar_fast`, `decode_scalar_fast`
// - `skip_container_subtree` & `keep_whole_container_subtree` (register-only)
// - `scan_flat_obj_array` (register-only array-of-flat-objects loop with pre-rebased cursors,
//   single-key 1-register compare, dense 1-byte skip jump table, and pre-reserved output buffers)
// - `scan_tree_walk` (`.Guide`-only stack; matched containers always run `keep_whole_container_subtree`
//   so `stop_early` can never truncate them)

@(private = "file")
Sub_Frame :: struct {
	out_node: u32,
	rem:      u32,
	is_obj:   bool,
}

@(private = "file")
decode_key_op :: proc "contextless" (
	kop: u8,
	tree: []u8,
	pos: ^int,
	dict_nodes: []tape.Node,
	dict_n: u32,
	doc_src: []u8,
	str_raw: []u8,
	str_base: u64,
	str_cur: ^u64, str_end: u64, str_ascii_flag: u16,
	bin_cur: ^u64, bin_end: u64,
	num_cur: ^u64, num_end: u64,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
	$VALIDATE: bool,
) -> (tok: tape.Node, dict_id: int, err: Error) #no_bounds_check {
	tlen := len(tree)
	dict_id = -1
	if intrinsics.expect(kop <= OP_KEY_DICT_MAX, true) {
		id := u32(kop)
		if intrinsics.expect(id >= dict_n, false) { return {}, -1, ierr(.Bad_Data, "key dict id", u64(pos^)) }
		when !VALIDATE { tok = dict_nodes[id]; dict_id = int(id) }
		return
	}
	switch kop {
	case OP_KEY_DICT_U16:
		if tlen - pos^ < 2 { return {}, -1, ierr(.Bad_Stream, "key u16", u64(pos^)) }
		id := u32(get_u16(tree, pos^)); pos^ += 2
		if id >= dict_n { return {}, -1, ierr(.Bad_Data, "key dict id", u64(pos^)) }
		when !VALIDATE { tok = dict_nodes[id]; dict_id = int(id) }
	case OP_KEY_DICT_U32:
		if tlen - pos^ < 4 { return {}, -1, ierr(.Bad_Stream, "key u32", u64(pos^)) }
		id := get_u32(tree, pos^); pos^ += 4
		if id >= dict_n { return {}, -1, ierr(.Bad_Data, "key dict id", u64(pos^)) }
		when !VALIDATE { tok = dict_nodes[id]; dict_id = int(id) }
	case OP_KEY_STR_VAR, OP_KEY_PLAIN_VAR:
		l, ok := read_uvarint(tree, pos)
		if !ok || l > u64(max(u32)) || l > str_end - str_cur^ {
			return {}, -1, ierr(.Bad_Stream, "key str", u64(pos^))
		}
		lo := str_cur^
		str_cur^ += l
		is_ascii, uerr := check_str_utf8(str_raw, lo - str_base, l, str_end - str_base, pos^, CHECK_UTF8, LAZY_UTF8)
		if uerr.kind != .None { return {}, -1, uerr }
		when !VALIDATE {
			knd := tape.Kind.Plain if kop == OP_KEY_PLAIN_VAR else tape.Kind.String
			sp := (tape.SPELLING_ASCII if is_ascii else u16(0)) when LAZY_UTF8 else str_ascii_flag
			tok = {lo = lo, n = u32(l), kind = knd, role = .Key, spelling = sp}
		}
		when VALIDATE || !LAZY_UTF8 { _ = is_ascii }
	case OP_KEY_PLAIN_DICT:
		id, ok := read_uvarint(tree, pos)
		if !ok || id >= u64(dict_n) { return {}, -1, ierr(.Bad_Data, "plain key dict", u64(pos^)) }
		when !VALIDATE {
			tok = dict_nodes[int(id)]
			tok.kind = .Plain
			dict_id = int(id)
		}
	case OP_KEY_TEXT_MARKER:
		when !VALIDATE {
			tok = {lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY}
		}
	case OP_KEY_PLACED:
		col_idx, ok := read_uvarint(tree, pos)
		if !ok || col_idx == 0 || col_idx > u64(max(u32)) {
			return {}, -1, ierr(.Bad_Data, "placed key", u64(pos^))
		}
		when !VALIDATE {
			tok = {lo = col_idx, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
		}
	case OP_KEY_TYPED:
		if pos^ >= tlen { return {}, -1, ierr(.Bad_Stream, "typed key", u64(pos^)) }
		vop := tree[pos^]; pos^ += 1
		// Handle dictionary-backed scalar ops explicitly so `dict_id` is preserved accurately.
		switch vop {
		case OP_VAL_STR_DICT_U8:
			if pos^ >= tlen { return {}, -1, ierr(.Bad_Stream, "str dict u8", u64(pos^)) }
			id := u32(tree[pos^]); pos^ += 1
			if id >= dict_n { return {}, -1, ierr(.Bad_Data, "str dict id", u64(pos^)) }
			when !VALIDATE { tok = dict_nodes[id]; tok.role = .Key; dict_id = int(id) }
			return
		case OP_VAL_STR_DICT_U16:
			if tlen - pos^ < 2 { return {}, -1, ierr(.Bad_Stream, "str dict u16", u64(pos^)) }
			id := u32(get_u16(tree, pos^)); pos^ += 2
			if id >= dict_n { return {}, -1, ierr(.Bad_Data, "str dict id", u64(pos^)) }
			when !VALIDATE { tok = dict_nodes[id]; tok.role = .Key; dict_id = int(id) }
			return
		case OP_VAL_STR_DICT_U32:
			if tlen - pos^ < 4 { return {}, -1, ierr(.Bad_Stream, "str dict u32", u64(pos^)) }
			id := get_u32(tree, pos^); pos^ += 4
			if id >= dict_n { return {}, -1, ierr(.Bad_Data, "str dict id", u64(pos^)) }
			when !VALIDATE { tok = dict_nodes[id]; tok.role = .Key; dict_id = int(id) }
			return
		case OP_VAL_PLAIN_DICT:
			id, ok := read_uvarint(tree, pos)
			if !ok || id >= u64(dict_n) { return {}, -1, ierr(.Bad_Data, "plain dict id", u64(pos^)) }
			when !VALIDATE { tok = dict_nodes[int(id)]; tok.kind = .Plain; tok.role = .Key; dict_id = int(id) }
			return
		}
		old_s := str_cur^
		when !(CHECK_UTF8 && LAZY_UTF8) { _ = old_s }
		pass_ascii := tape.SPELLING_ASCII when LAZY_UTF8 else str_ascii_flag
		pass_base := str_base if VALIDATE else u64(0)
		pass_src := str_raw if VALIDATE else doc_src
		tok_err: Error
		tok, tok_err = decode_scalar_op(vop, .Key, false, false, pass_src, tree, pos, dict_nodes, str_cur, str_end, pass_ascii, bin_cur, bin_end, num_cur, num_end, VALIDATE, dict_n if VALIDATE else 0, pass_base)
		if tok_err.kind != .None { return {}, -1, tok_err }
		when CHECK_UTF8 && LAZY_UTF8 {
			if str_cur^ > old_s {
				valid, is_ascii := kernel.utf8_valid(str_raw[int(old_s - str_base) : int(str_cur^ - str_base)])
				if !valid { return {}, -1, ierr(.Bad_Utf8, "lazy typed key utf8", u64(pos^)) }
				when !VALIDATE {
					if !is_ascii { tok.spelling &~= tape.SPELLING_ASCII }
				} else {
					_ = is_ascii
				}
			}
		}
	case:
		return {}, -1, ierr(.Bad_Data, "expected key opcode", u64(pos^ - 1))
	}
	return
}

@(private = "file")
skip_scalar_fast :: #force_inline proc "contextless" (
	op: u8,
	tree: []u8,
	str_raw: []u8,
	dict_nodes: []tape.Node,
	dict_n: u32,
	allow_dates, allow_tmpls: bool,
	str_base, str_end, bin_end, num_end: u64,
	pos: ^int,
	ni: ^u32,
	str_cur, bin_cur, num_cur: ^u64,
	str_ascii_flag: u16,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
) -> (is_container: bool, err: Error) #no_bounds_check {
	tlen := len(tree)
	if op >= OP_VAL_STR_LEN_LO && op <= OP_VAL_STR_LEN_HI {
		l := u64(op - OP_VAL_STR_LEN_LO) + 1
		if intrinsics.expect(l > str_end - str_cur^, false) { return false, ierr(.Bad_Stream, "short str", u64(pos^)) }
		lo_rel := str_cur^ - str_base
		str_cur^ += l
		_, uerr := check_str_utf8(str_raw, lo_rel, l, str_end - str_base, pos^, CHECK_UTF8, LAZY_UTF8)
		if uerr.kind != .None { return false, uerr }
		ni^ += 1
		return false, {}
	}
	switch op {
	case OP_VAL_STR_VAR:
		l, ok := read_uvarint(tree, pos)
		if intrinsics.expect(!ok || l > u64(max(u32)) || l > str_end - str_cur^, false) {
			return false, ierr(.Bad_Stream, "str var", u64(pos^))
		}
		lo_rel := str_cur^ - str_base
		str_cur^ += l
		_, uerr := check_str_utf8(str_raw, lo_rel, l, str_end - str_base, pos^, CHECK_UTF8, LAZY_UTF8)
		if uerr.kind != .None { return false, uerr }
		ni^ += 1
		return false, {}
	case OP_VAL_STR_DICT_U8:
		if intrinsics.expect(pos^ >= tlen, false) { return false, ierr(.Bad_Stream, "str dict u8", u64(pos^)) }
		id := u32(tree[pos^]); pos^ += 1
		if intrinsics.expect(id >= dict_n, false) { return false, ierr(.Bad_Data, "str dict id", u64(pos^)) }
		ni^ += 1
		return false, {}
	case OP_VAL_I32, OP_VAL_F32:
		if intrinsics.expect(num_end - num_cur^ < 4, false) { return false, ierr(.Bad_Stream, "num32", u64(pos^)) }
		num_cur^ += 4
		ni^ += 1
		return false, {}
	case OP_VAL_I64, OP_VAL_U64, OP_VAL_F64:
		if intrinsics.expect(num_end - num_cur^ < 8, false) { return false, ierr(.Bad_Stream, "num64", u64(pos^)) }
		num_cur^ += 8
		ni^ += 1
		return false, {}
	case OP_VAL_NULL, OP_VAL_FALSE, OP_VAL_TRUE, OP_VAL_STR_EMPTY:
		ni^ += 1
		return false, {}
	case OP_ARR_INLINE_LO ..= OP_OBJ_VAR:
		return true, {}
	case:
		old_s := str_cur^
		when !(CHECK_UTF8 && LAZY_UTF8) { _ = old_s }
		_, terr := decode_scalar_op(op, .Value, allow_dates, allow_tmpls, str_raw, tree, pos, dict_nodes, str_cur, str_end, str_ascii_flag, bin_cur, bin_end, num_cur, num_end, true, dict_n, str_base)
		if terr.kind != .None { return false, terr }
		when CHECK_UTF8 && LAZY_UTF8 {
			if str_cur^ > old_s {
				valid, _ := kernel.utf8_valid(str_raw[int(old_s - str_base) : int(str_cur^ - str_base)])
				if !valid { return false, ierr(.Bad_Utf8, "lazy str utf8", u64(pos^)) }
			}
		}
		ni^ += 1
		return false, {}
	}
}

@(private = "file")
decode_scalar_fast :: #force_inline proc "contextless" (
	op: u8,
	tree: []u8,
	doc_src: []u8,
	str_raw: []u8,
	dict_nodes: []tape.Node,
	dict_n: u32,
	allow_dates, allow_tmpls: bool,
	str_base, str_end, bin_end, num_end: u64,
	pos: ^int,
	str_cur, bin_cur, num_cur: ^u64,
	str_ascii_flag: u16,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
) -> (tok: tape.Node, dict_id: int, is_container: bool, err: Error) #no_bounds_check {
	tlen := len(tree)
	dict_id = -1
	if op >= OP_VAL_STR_LEN_LO && op <= OP_VAL_STR_LEN_HI {
		l := u64(op - OP_VAL_STR_LEN_LO) + 1
		if intrinsics.expect(l > str_end - str_cur^, false) { return {}, -1, false, ierr(.Bad_Stream, "short str", u64(pos^)) }
		lo := str_cur^
		str_cur^ += l
		is_ascii, uerr := check_str_utf8(str_raw, lo - str_base, l, str_end - str_base, pos^, CHECK_UTF8, LAZY_UTF8)
		if uerr.kind != .None { return {}, -1, false, uerr }
		when !LAZY_UTF8 { _ = is_ascii }
		sp := (tape.SPELLING_ASCII if is_ascii else u16(0)) when LAZY_UTF8 else str_ascii_flag
		return {lo = lo, n = u32(l), kind = .String, role = .Value, spelling = sp}, -1, false, {}
	}
	switch op {
	case OP_VAL_STR_VAR:
		l, ok := read_uvarint(tree, pos)
		if intrinsics.expect(!ok || l > u64(max(u32)) || l > str_end - str_cur^, false) {
			return {}, -1, false, ierr(.Bad_Stream, "str var", u64(pos^))
		}
		lo := str_cur^
		str_cur^ += l
		is_ascii, uerr := check_str_utf8(str_raw, lo - str_base, l, str_end - str_base, pos^, CHECK_UTF8, LAZY_UTF8)
		if uerr.kind != .None { return {}, -1, false, uerr }
		when !LAZY_UTF8 { _ = is_ascii }
		sp := (tape.SPELLING_ASCII if is_ascii else u16(0)) when LAZY_UTF8 else str_ascii_flag
		return {lo = lo, n = u32(l), kind = .String, role = .Value, spelling = sp}, -1, false, {}
	case OP_VAL_STR_DICT_U8:
		if intrinsics.expect(pos^ >= tlen, false) { return {}, -1, false, ierr(.Bad_Stream, "str dict u8", u64(pos^)) }
		id := u32(tree[pos^]); pos^ += 1
		if intrinsics.expect(id >= dict_n, false) { return {}, -1, false, ierr(.Bad_Data, "str dict id", u64(pos^)) }
		tok = dict_nodes[id]; tok.role = .Value
		return tok, int(id), false, {}
	case OP_VAL_I32:
		if intrinsics.expect(num_end - num_cur^ < 4, false) { return {}, -1, false, ierr(.Bad_Stream, "i32", u64(pos^)) }
		lo := num_cur^; num_cur^ += 4
		return {lo = lo, n = 4, kind = .Number, role = .Value, spelling = NUM_I32}, -1, false, {}
	case OP_VAL_F32:
		if intrinsics.expect(num_end - num_cur^ < 4, false) { return {}, -1, false, ierr(.Bad_Stream, "f32", u64(pos^)) }
		lo := num_cur^; num_cur^ += 4
		return {lo = lo, n = 4, kind = .Number, role = .Value, spelling = NUM_F32}, -1, false, {}
	case OP_VAL_I64:
		if intrinsics.expect(num_end - num_cur^ < 8, false) { return {}, -1, false, ierr(.Bad_Stream, "i64", u64(pos^)) }
		lo := num_cur^; num_cur^ += 8
		return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_I64}, -1, false, {}
	case OP_VAL_U64:
		if intrinsics.expect(num_end - num_cur^ < 8, false) { return {}, -1, false, ierr(.Bad_Stream, "u64", u64(pos^)) }
		lo := num_cur^; num_cur^ += 8
		return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_U64}, -1, false, {}
	case OP_VAL_F64:
		if intrinsics.expect(num_end - num_cur^ < 8, false) { return {}, -1, false, ierr(.Bad_Stream, "f64", u64(pos^)) }
		lo := num_cur^; num_cur^ += 8
		return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_F64}, -1, false, {}
	case OP_VAL_NULL:
		return {kind = .Null, role = .Value}, -1, false, {}
	case OP_VAL_FALSE:
		return {kind = .False, role = .Value}, -1, false, {}
	case OP_VAL_TRUE:
		return {kind = .True, role = .Value}, -1, false, {}
	case OP_VAL_STR_EMPTY:
		return {lo = 0, n = 0, kind = .String, role = .Value, spelling = tape.SPELLING_ASCII}, -1, false, {}
	case OP_VAL_STR_DICT_U16:
		if tlen - pos^ < 2 { return {}, -1, false, ierr(.Bad_Stream, "str dict u16", u64(pos^)) }
		id := u32(get_u16(tree, pos^)); pos^ += 2
		if id >= dict_n { return {}, -1, false, ierr(.Bad_Data, "str dict id", u64(pos^)) }
		tok = dict_nodes[id]; tok.role = .Value
		return tok, int(id), false, {}
	case OP_VAL_STR_DICT_U32:
		if tlen - pos^ < 4 { return {}, -1, false, ierr(.Bad_Stream, "str dict u32", u64(pos^)) }
		id := get_u32(tree, pos^); pos^ += 4
		if id >= dict_n { return {}, -1, false, ierr(.Bad_Data, "str dict id", u64(pos^)) }
		tok = dict_nodes[id]; tok.role = .Value
		return tok, int(id), false, {}
	case OP_VAL_PLAIN_DICT:
		id, ok := read_uvarint(tree, pos)
		if !ok || id >= u64(dict_n) { return {}, -1, false, ierr(.Bad_Data, "plain dict id", u64(pos^)) }
		tok = dict_nodes[int(id)]; tok.kind = .Plain; tok.role = .Value
		return tok, int(id), false, {}
	case OP_ARR_INLINE_LO ..= OP_OBJ_VAR:
		return {}, -1, true, {}
	case:
		old_s := str_cur^
		when !(CHECK_UTF8 && LAZY_UTF8) { _ = old_s }
		terr: Error
		tok, terr = decode_scalar_op(op, .Value, allow_dates, allow_tmpls, doc_src, tree, pos, dict_nodes, str_cur, str_end, str_ascii_flag, bin_cur, bin_end, num_cur, num_end, false, 0, 0)
		if terr.kind != .None { return {}, -1, false, terr }
		when CHECK_UTF8 && LAZY_UTF8 {
			if str_cur^ > old_s {
				valid, is_ascii := kernel.utf8_valid(str_raw[int(old_s - str_base) : int(str_cur^ - str_base)])
				if !valid { return {}, -1, false, ierr(.Bad_Utf8, "lazy str utf8", u64(pos^)) }
				if !is_ascii { tok.spelling &~= tape.SPELLING_ASCII }
			}
		}
		return tok, -1, false, {}
	}
}

@(private = "file")
skip_container_subtree :: #force_no_inline proc(
	tree: []u8,
	str_raw: []u8,
	dict_nodes: []tape.Node,
	dict_n: u32,
	node_count, count_overflow: u32,
	allow_dates, allow_tmpls: bool,
	str_base, str_end, bin_end, num_end: u64,
	init_rem: u32,
	init_is_obj: bool,
	max_depth_rem: u32,
	sc: ^Scan_Cursor,
	allocator: runtime.Allocator,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
) -> Error #no_bounds_check {
	if max_depth_rem == 0 {
		return limit_err(.Depth, "max_depth", u64(sc.pos))
	}
	stack_inline: [64]Sub_Frame = ---
	stack_heap: [dynamic]Sub_Frame
	stack_heap.allocator = allocator
	defer if cap(stack_heap) > 0 { delete(stack_heap) }

	tlen := len(tree)
	pos := sc.pos
	ni := sc.ni
	ci := sc.ci
	str_cur := sc.str_cur
	bin_cur := sc.bin_cur
	num_cur := sc.num_cur
	str_ascii_flag := u16(0) if (CHECK_UTF8 && !LAZY_UTF8) else tape.SPELLING_ASCII

	ssp := 1
	s_rem := init_rem
	s_is_obj := init_is_obj
	s_want_key := init_is_obj

	for {
		if s_want_key {
			if intrinsics.expect(pos >= tlen, false) { return ierr(.Bad_Stream, "tree truncated", u64(pos)) }
			if intrinsics.expect(ni >= node_count, false) { return ierr(.Bad_Stream, "tree node overflow", u64(pos)) }
			kop := tree[pos]; pos += 1
			if intrinsics.expect(kop <= OP_KEY_DICT_MAX, true) {
				if intrinsics.expect(u32(kop) >= dict_n, false) { return ierr(.Bad_Data, "key dict id", u64(pos)) }
			} else {
				_, _, kerr := decode_key_op(kop, tree, &pos, dict_nodes, dict_n, str_raw, str_raw, str_base, &str_cur, str_end, str_ascii_flag, &bin_cur, bin_end, &num_cur, num_end, CHECK_UTF8, LAZY_UTF8, true)
				if kerr.kind != .None { return kerr }
			}
			ni += 1
			s_want_key = false
		}

		if intrinsics.expect(pos >= tlen, false) { return ierr(.Bad_Stream, "tree truncated", u64(pos)) }
		if intrinsics.expect(ni >= node_count, false) { return ierr(.Bad_Stream, "tree node overflow", u64(pos)) }
		op := tree[pos]; pos += 1
		is_c, serr := skip_scalar_fast(op, tree, str_raw, dict_nodes, dict_n, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, &pos, &ni, &str_cur, &bin_cur, &num_cur, str_ascii_flag, CHECK_UTF8, LAZY_UTF8)
		if serr.kind != .None { return serr }
		if is_c {
			c_is_obj, cc, cerr := open_container_checked(op, tree, node_count, count_overflow, &pos, &ni, &ci)
			if cerr.kind != .None { return cerr }
			if cc > 0 {
				if u32(ssp) >= max_depth_rem {
					return limit_err(.Depth, "max_depth", u64(pos))
				}
				slot := ssp - 1
				saved := Sub_Frame{rem = s_rem, is_obj = s_is_obj}
				if slot < 64 {
					stack_inline[slot] = saved
				} else {
					if _, aerr := append(&stack_heap, saved); aerr != nil {
						return ierr(.Out_Of_Memory, "skip depth stack")
					}
				}
				ssp += 1
				s_rem = cc
				s_is_obj = c_is_obj
				s_want_key = c_is_obj
				continue
			}
		}

		s_rem -= 1
		if intrinsics.expect(s_rem > 0, true) {
			s_want_key = s_is_obj
			continue
		}
		for {
			ssp -= 1
			if ssp == 0 {
				sc^ = {pos, ni, ci, str_cur, bin_cur, num_cur}
				return {}
			}
			pslot := ssp - 1
			pf := stack_inline[pslot] if pslot < 64 else pop(&stack_heap)
			s_rem = pf.rem - 1
			s_is_obj = pf.is_obj
			if s_rem > 0 {
				s_want_key = s_is_obj
				break
			}
		}
	}
}

@(private = "file")
skip_val_with_cursor :: #force_no_inline proc(
	tree: []u8,
	str_raw: []u8,
	dict_nodes: []tape.Node,
	dict_n: u32,
	node_count, count_overflow: u32,
	allow_dates, allow_tmpls: bool,
	str_base, str_end, bin_end, num_end: u64,
	max_depth_rem: u32,
	sc: ^Scan_Cursor,
	allocator: runtime.Allocator,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
) -> Error #no_bounds_check {
	if intrinsics.expect(sc.pos >= len(tree), false) { return ierr(.Bad_Stream, "tree truncated", u64(sc.pos)) }
	if intrinsics.expect(sc.ni >= node_count, false) { return ierr(.Bad_Stream, "tree node overflow", u64(sc.pos)) }
	op := tree[sc.pos]; sc.pos += 1
	return skip_val_op_cursor(op, tree, str_raw, dict_nodes, dict_n, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, max_depth_rem, sc, allocator, CHECK_UTF8, LAZY_UTF8)
}

@(private = "file")
skip_val_op_cursor :: #force_no_inline proc(
	op: u8,
	tree: []u8,
	str_raw: []u8,
	dict_nodes: []tape.Node,
	dict_n: u32,
	node_count, count_overflow: u32,
	allow_dates, allow_tmpls: bool,
	str_base, str_end, bin_end, num_end: u64,
	max_depth_rem: u32,
	sc: ^Scan_Cursor,
	allocator: runtime.Allocator,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
) -> Error #no_bounds_check {
	str_ascii_flag := u16(0) if (CHECK_UTF8 && !LAZY_UTF8) else tape.SPELLING_ASCII
	is_c, serr := skip_scalar_fast(op, tree, str_raw, dict_nodes, dict_n, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, &sc.pos, &sc.ni, &sc.str_cur, &sc.bin_cur, &sc.num_cur, str_ascii_flag, CHECK_UTF8, LAZY_UTF8)
	if serr.kind != .None { return serr }
	if is_c {
		c_is_obj, cc, cerr := open_container_checked(op, tree, node_count, count_overflow, &sc.pos, &sc.ni, &sc.ci)
		if cerr.kind != .None { return cerr }
		if cc > 0 {
			return skip_container_subtree(tree, str_raw, dict_nodes, dict_n, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, cc, c_is_obj, max_depth_rem, sc, allocator, CHECK_UTF8, LAZY_UTF8)
		}
	}
	return {}
}

// Register-only whole-subtree copier for non-empty matched containers (`cc > 0`).
@(private = "file")
keep_whole_container_subtree :: #force_no_inline proc(
	file_data: []u8,
	st: Tree_Streams,
	dict_nodes: []tape.Node,
	dict_n: u32,
	node_count, count_overflow: u32,
	allow_dates, allow_tmpls: bool,
	str_base, str_end, bin_end, num_end: u64,
	init_out: u32,
	init_rem: u32,
	init_is_obj: bool,
	max_depth_rem: u32,
	copy_ctx: ^Tree_Copy_Ctx,
	out_nodes: ^[dynamic]tape.Node,
	out_counts: ^[dynamic]tape.Child_Count,
	max_nodes: u32,
	sc: ^Scan_Cursor,
	allocator: runtime.Allocator,
	$BORROW: bool,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
) -> Error #no_bounds_check {
	if max_depth_rem == 0 {
		return limit_err(.Depth, "max_depth", u64(sc.pos))
	}
	stack_inline: [64]Sub_Frame = ---
	stack_heap: [dynamic]Sub_Frame
	stack_heap.allocator = allocator
	defer if cap(stack_heap) > 0 { delete(stack_heap) }

	tree := st.tree_raw
	tlen := len(tree)
	pos := sc.pos
	ni := sc.ni
	ci := sc.ci
	str_cur := sc.str_cur
	bin_cur := sc.bin_cur
	num_cur := sc.num_cur
	str_ascii_flag := u16(0) if (CHECK_UTF8 && !LAZY_UTF8) else tape.SPELLING_ASCII
	doc_src := file_data if BORROW else st.strings_raw

	ksp := 1
	k_out := init_out
	k_rem := init_rem
	k_is_obj := init_is_obj
	k_want_key := init_is_obj

	for {
		if k_want_key {
			if intrinsics.expect(pos >= tlen, false) { return ierr(.Bad_Stream, "tree truncated", u64(pos)) }
			if intrinsics.expect(ni >= node_count, false) { return ierr(.Bad_Stream, "tree node overflow", u64(pos)) }
			kop := tree[pos]; pos += 1
			ktok: tape.Node
			kdict := -1
			if intrinsics.expect(kop <= OP_KEY_DICT_MAX, true) {
				id := u32(kop)
				if intrinsics.expect(id >= dict_n, false) { return ierr(.Bad_Data, "key dict id", u64(pos)) }
				ktok = dict_nodes[id]
				kdict = int(id)
			} else {
				kerr: Error
				ktok, kdict, kerr = decode_key_op(kop, tree, &pos, dict_nodes, dict_n, doc_src, st.strings_raw, str_base, &str_cur, str_end, str_ascii_flag, &bin_cur, bin_end, &num_cur, num_end, CHECK_UTF8, LAZY_UTF8, false)
				if kerr.kind != .None { return kerr }
			}
			ni += 1
			_, eerr := emit_tok(copy_ctx, out_nodes, ktok, kdict, max_nodes, BORROW)
			if eerr.kind != .None { return eerr }
			k_want_key = false
		}

		if intrinsics.expect(pos >= tlen, false) { return ierr(.Bad_Stream, "tree truncated", u64(pos)) }
		if intrinsics.expect(ni >= node_count, false) { return ierr(.Bad_Stream, "tree node overflow", u64(pos)) }
		op := tree[pos]; pos += 1
		vtok, vdict, is_c, derr := decode_scalar_fast(op, tree, doc_src, st.strings_raw, dict_nodes, dict_n, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, &pos, &str_cur, &bin_cur, &num_cur, str_ascii_flag, CHECK_UTF8, LAZY_UTF8)
		if derr.kind != .None { return derr }
		if !is_c {
			ni += 1
			_, eerr := emit_tok(copy_ctx, out_nodes, vtok, vdict, max_nodes, BORROW)
			if eerr.kind != .None { return eerr }
		} else {
			c_is_obj, cc, cerr := open_container_checked(op, tree, node_count, count_overflow, &pos, &ni, &ci)
			if cerr.kind != .None { return cerr }
			sat := u16(min(cc, u32(tape.MAX_CHILDREN)))
			knd := tape.Kind.Object if c_is_obj else tape.Kind.Array
			sub_out, eerr := emit_tree_node(out_nodes, {lo = 0, n = 1, kind = knd, role = .Value, spelling = sat}, max_nodes)
			if eerr.kind != .None { return eerr }
			if cc >= u32(tape.MAX_CHILDREN) {
				if _, aerr := append(out_counts, tape.Child_Count{node = tape.Node_Index(sub_out), count = cc}); aerr != nil {
					return ierr(.Out_Of_Memory, "scan tree counts")
				}
			}
			if cc > 0 {
				if u32(ksp) >= max_depth_rem {
					return limit_err(.Depth, "max_depth", u64(pos))
				}
				slot := ksp - 1
				saved := Sub_Frame{out_node = k_out, rem = k_rem, is_obj = k_is_obj}
				if slot < 64 {
					stack_inline[slot] = saved
				} else {
					if _, aerr := append(&stack_heap, saved); aerr != nil {
						return ierr(.Out_Of_Memory, "keep depth stack")
					}
				}
				ksp += 1
				k_out = sub_out
				k_rem = cc
				k_is_obj = c_is_obj
				k_want_key = c_is_obj
				continue
			}
		}

		k_rem -= 1
		if intrinsics.expect(k_rem > 0, true) {
			k_want_key = k_is_obj
			continue
		}
		for {
			out_nodes[k_out].n = u32(len(out_nodes^)) - k_out
			ksp -= 1
			if ksp == 0 {
				sc^ = {pos, ni, ci, str_cur, bin_cur, num_cur}
				return {}
			}
			pslot := ksp - 1
			pf := stack_inline[pslot] if pslot < 64 else pop(&stack_heap)
			k_out = pf.out_node
			k_rem = pf.rem - 1
			k_is_obj = pf.is_obj
			if k_rem > 0 {
				k_want_key = k_is_obj
				break
			}
		}
	}
}

@(private = "file")
Flat_Scan_Args :: struct {
	file_data:      []u8,
	st:             Tree_Streams,
	node_count:     u32,
	count_overflow: u32,
	allow_dates:    bool,
	allow_tmpls:    bool,
	doc_dups:       tape.Duplicates,
	demand:         ^tape.Demand,
	obj_dnode:      u32,
	dict_row:       []i16,
	dict_nodes:     []tape.Node,
	dict_n:         u32,
	arr_cc:         u32,
	arr_out_idx:    u32,
	arr_depth:      u32,
	max_nodes:      u32,
	max_depth:      u32,
	copy_ctx:       ^Tree_Copy_Ctx,
	out_nodes:      ^[dynamic]tape.Node,
	out_counts:     ^[dynamic]tape.Child_Count,
	answers:        ^Tree_Ans_Buf,
	missing:        ^[dynamic]Tree_Miss,
	miss_names:     ^[dynamic]u8,
	sc:             ^Scan_Cursor,
	allocator:      runtime.Allocator,
}

@(private = "file", cold)
read_uvarint_slow :: #force_no_inline proc "contextless" (tree: []u8, pos: int) -> (val: u64, next_pos: int, ok: bool) #no_bounds_check {
	p := pos
	val, ok = read_uvarint(tree, &p)
	return val, p, ok
}

@(private = "file", cold)
decode_flat_rare_value :: #force_no_inline proc(
	op: u8,
	a: ^Flat_Scan_Args,
	doc_src: []u8,
	str_base, str_end, bin_end, num_end: u64,
	str_ascii_flag: u16,
	key_tok: tape.Node,
	key_dict_id: int,
	rel: int,
	max_depth_rem: u32,
	tmp: ^Scan_Cursor,
	$BORROW: bool,
	$CHECK_UTF8: bool,
) -> Error #no_bounds_check {
	vtok, vdict, is_c, derr := decode_scalar_fast(op, a.st.tree_raw, doc_src, a.st.strings_raw, a.dict_nodes, a.dict_n, a.allow_dates, a.allow_tmpls, str_base, str_end, bin_end, num_end, &tmp.pos, &tmp.str_cur, &tmp.bin_cur, &tmp.num_cur, str_ascii_flag, CHECK_UTF8, false)
	if derr.kind != .None { return derr }
	dn := &a.demand.nodes[a.obj_dnode]
	to := a.demand.edges[dn.edges + u32(rel)].to
	if !is_c {
		tmp.ni += 1
		if _, kerr := emit_tok(a.copy_ctx, a.out_nodes, key_tok, key_dict_id, a.max_nodes, BORROW); kerr.kind != .None { return kerr }
		vidx, verr := emit_tok(a.copy_ctx, a.out_nodes, vtok, vdict, a.max_nodes, BORROW)
		if verr.kind != .None { return verr }
		return emit_end_paths(a.answers, a.demand, to, tape.Node_Index(vidx))
	}
	if _, kerr := emit_tok(a.copy_ctx, a.out_nodes, key_tok, key_dict_id, a.max_nodes, BORROW); kerr.kind != .None { return kerr }
	c_is_obj, sub_cc, cerr := open_container_checked(op, a.st.tree_raw, a.node_count, a.count_overflow, &tmp.pos, &tmp.ni, &tmp.ci)
	if cerr.kind != .None { return cerr }
	knd := tape.Kind.Object if c_is_obj else tape.Kind.Array
	sub_out, eerr := emit_tree_node(a.out_nodes, {lo = 0, n = 1, kind = knd, role = .Value, spelling = u16(min(sub_cc, u32(tape.MAX_CHILDREN)))}, a.max_nodes)
	if eerr.kind != .None { return eerr }
	if sub_cc >= u32(tape.MAX_CHILDREN) {
		if _, aerr := append(a.out_counts, tape.Child_Count{node = tape.Node_Index(sub_out), count = sub_cc}); aerr != nil {
			return ierr(.Out_Of_Memory, "scan tree counts")
		}
	}
	if eerr2 := emit_end_paths(a.answers, a.demand, to, tape.Node_Index(sub_out)); eerr2.kind != .None { return eerr2 }
	if sub_cc > 0 {
		return keep_whole_container_subtree(a.file_data, a.st, a.dict_nodes, a.dict_n, a.node_count, a.count_overflow, a.allow_dates, a.allow_tmpls, str_base, str_end, bin_end, num_end, sub_out, sub_cc, c_is_obj, max_depth_rem, a.copy_ctx, a.out_nodes, a.out_counts, a.max_nodes, tmp, a.allocator, BORROW, CHECK_UTF8, false)
	}
	return {}
}

// Register-only scanner for a non-empty array of flat leaf objects (`arr[].{k1,...}`).
// Never takes `&pos`/`&ni`/`&ci`/`&str_cur`/`&bin_cur`/`&num_cur` anywhere in the function body so all
// 6 stream cursors stay pinned to CPU registers on every skip and matched scalar.
@(private = "file")
scan_flat_obj_array :: #force_no_inline proc(
	a: ^Flat_Scan_Args,
	$BORROW: bool,
	$CHECK_UTF8: bool,
) -> (handled: bool, err: Error) #no_bounds_check {
	file_data := a.file_data
	st := a.st
	node_count := a.node_count
	count_overflow := a.count_overflow
	allow_dates := a.allow_dates
	allow_tmpls := a.allow_tmpls
	doc_dups := a.doc_dups
	demand := a.demand
	obj_dnode := a.obj_dnode
	dict_nodes := a.dict_nodes
	dict_n := a.dict_n
	arr_cc := a.arr_cc
	arr_out_idx := a.arr_out_idx
	arr_depth := a.arr_depth
	max_nodes := a.max_nodes
	max_depth := a.max_depth
	copy_ctx := a.copy_ctx
	out_nodes := a.out_nodes
	out_counts := a.out_counts
	answers := a.answers
	missing := a.missing
	miss_names := a.miss_names
	allocator := a.allocator

	tree := st.tree_raw
	tree_p := raw_data(tree)
	tlen := len(tree)
	str_raw := st.strings_raw
	str_base := st.strings_off when BORROW else u64(0)
	bin_base := st.bytes_off when BORROW else u64(0)
	num_base := st.nums_off when BORROW else u64(0)
	str_end := str_base + u64(len(str_raw))
	bin_end := bin_base + u64(len(st.bytes_raw))
	num_end := num_base + u64(len(st.nums_raw))
	str_ascii_flag := u16(0) if CHECK_UTF8 else tape.SPELLING_ASCII
	doc_src := file_data if BORROW else str_raw

	dn := &demand.nodes[obj_dnode]
	edges := demand.edges[dn.edges:][:dn.n_edges]
	edges_p := raw_data(edges)
	dict_row_p := raw_data(a.dict_row)
	dict_p := raw_data(dict_nodes)
	max_depth_rem := (max_depth - arr_depth - 1) if arr_depth + 1 < max_depth else u32(0)

	// Detect single-key fast path (`dn.n_edges == 1` mapped to a single inline dict opcode `0..=0x3F`).
	single_kop := i32(-1)
	single_to := u32(0)
	single_ends := demand.ends[0:0]
	if dn.n_edges == 1 {
		hits := 0
		limit_id := min(int(dict_n), int(OP_KEY_DICT_MAX) + 1)
		for id in 0 ..< limit_id {
			if dict_row_p[id] == 0 {
				single_kop = i32(id)
				hits += 1
			}
		}
		if hits != 1 {
			single_kop = -1
		} else {
			single_to = edges_p[0].to
			sdn := &demand.nodes[single_to]
			single_ends = demand.ends[sdn.ends:][:sdn.n_ends]
		}
	}

	// Pre-reserve output nodes and answers once for the whole array.
	per_obj_nodes := u64(1) + 2 * u64(dn.names)
	est_nodes_u64 := u64(len(out_nodes^)) + u64(arr_cc) * per_obj_nodes
	want_cap := int(min(est_nodes_u64, u64(max_nodes), u64(node_count)))
	if want_cap > cap(out_nodes^) {
		if rerr := non_zero_reserve(out_nodes, want_cap - len(out_nodes^)); rerr != nil {
			return false, ierr(.Out_Of_Memory, "scan tree nodes reserve")
		}
	}
	ends_per_obj := u64(0)
	for &e in edges {
		ends_per_obj += u64(demand.nodes[e.to].n_ends)
	}
	fast_ans := false
	ans_inline := false
	est_ans := u64(arr_cc) * ends_per_obj
	if answers.inline_len == 0 && len(answers.heap) == 0 {
		if est_ans <= 128 {
			fast_ans = true
			ans_inline = true
		} else if est_ans <= u64(max_nodes) * 4 {
			if rerr := non_zero_reserve(&answers.heap, int(est_ans)); rerr == nil {
				fast_ans = true
			}
		}
	}
	fast_single_ans := fast_ans && single_kop >= 0 && len(single_ends) == 1
	single_end_path := single_ends[0] if fast_single_ans else u32(0)

	out_raw := (^runtime.Raw_Dynamic_Array)(out_nodes)
	out_p := ([^]tape.Node)(out_raw.data)
	out_len := out_raw.len
	out_cap := out_raw.cap
	ans_raw := (^runtime.Raw_Dynamic_Array)(&answers.heap)
	ans_p := ([^]Tree_Ans)(raw_data(answers.inline_buf[:])) if ans_inline else ([^]Tree_Ans)(ans_raw.data)
	ans_len := 0 if ans_inline else ans_raw.len
	ans_cap := 128 if ans_inline else ans_raw.cap

	sync_out :: #force_inline proc "contextless" (out_raw, ans_raw: ^runtime.Raw_Dynamic_Array, answers: ^Tree_Ans_Buf, out_len, ans_len: int, fast_ans, ans_inline: bool) {
		out_raw.len = out_len
		if fast_ans {
			if ans_inline {
				answers.inline_len = ans_len
			} else {
				ans_raw.len = ans_len
			}
		}
	}
	reload_out :: #force_inline proc "contextless" (out_raw, ans_raw: ^runtime.Raw_Dynamic_Array, answers: ^Tree_Ans_Buf, out_p: ^[^]tape.Node, out_len, out_cap: ^int, ans_p: ^[^]Tree_Ans, ans_len, ans_cap: ^int, fast_ans: bool, ans_inline: ^bool) {
		out_p^ = ([^]tape.Node)(out_raw.data)
		out_len^ = out_raw.len
		out_cap^ = out_raw.cap
		if fast_ans {
			if ans_inline^ {
				if ans_raw.len > 0 {
					ans_inline^ = false
					ans_p^ = ([^]Tree_Ans)(ans_raw.data)
					ans_len^ = ans_raw.len
					ans_cap^ = ans_raw.cap
				} else {
					ans_len^ = answers.inline_len
				}
			} else {
				ans_p^ = ([^]Tree_Ans)(ans_raw.data)
				ans_len^ = ans_raw.len
				ans_cap^ = ans_raw.cap
			}
		}
	}

	// Copy cursors into registers once; NEVER take `&pos`/`&ni`/`&ci`/`&str_cur`/`&bin_cur`/`&num_cur` below.
	pos := a.sc.pos
	ni := a.sc.ni
	ci := a.sc.ci
	str_cur := a.sc.str_cur
	bin_cur := a.sc.bin_cur
	num_cur := a.sc.num_cur
	max_n_i := int(max_nodes)
	obj_depth := u64(arr_depth + 1)

	for _ in 0 ..< arr_cc {
		if intrinsics.expect(pos >= tlen, false) { return false, ierr(.Bad_Stream, "tree truncated", u64(pos)) }
		if intrinsics.expect(ni >= node_count, false) { return false, ierr(.Bad_Stream, "tree node overflow", u64(pos)) }
		oop := tree_p[pos]; pos += 1

		cc: u32
		if intrinsics.expect(oop >= OP_OBJ_INLINE_LO && oop <= OP_OBJ_INLINE_HI, true) {
			cc = u32(oop - OP_OBJ_INLINE_LO)
			if intrinsics.expect(u64(cc) * 2 > u64(node_count - ni - 1), false) {
				return false, ierr(.Bad_Stream, "container child count exceeds nodes", u64(pos))
			}
			ni += 1
		} else if oop == OP_OBJ_VAR {
			tmp := Scan_Cursor{pos, ni, ci, str_cur, bin_cur, num_cur}
			_, vcc, cerr := open_container_checked(oop, tree, node_count, count_overflow, &tmp.pos, &tmp.ni, &tmp.ci)
			if cerr.kind != .None { return false, cerr }
			pos, ni, ci = tmp.pos, tmp.ni, tmp.ci
			cc = vcc
		} else {
			// Rare non-object element: emit node, record `step_refused`, skip if container.
			sync_out(out_raw, ans_raw, answers, out_len, ans_len, fast_ans, ans_inline)
			tmp := Scan_Cursor{pos, ni, ci, str_cur, bin_cur, num_cur}
			vtok, vdict, is_c, derr := decode_scalar_fast(oop, tree, doc_src, str_raw, dict_nodes, dict_n, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, &tmp.pos, &tmp.str_cur, &tmp.bin_cur, &tmp.num_cur, str_ascii_flag, CHECK_UTF8, false)
			if derr.kind != .None { return false, derr }
			if !is_c {
				tmp.ni += 1
				vidx, verr := emit_tok(copy_ctx, out_nodes, vtok, vdict, max_nodes, BORROW)
				if verr.kind != .None { return false, verr }
				for &e in edges {
					if ferr := emit_fail_paths(answers, demand, e.to, tape.step_refused(vtok.kind), u64(arr_depth), tape.Node_Index(vidx), tape.Node_Index(arr_out_idx)); ferr.kind != .None {
						return false, ferr
					}
				}
			} else {
				c_is_obj, sub_cc, cerr := open_container_checked(oop, tree, node_count, count_overflow, &tmp.pos, &tmp.ni, &tmp.ci)
				if cerr.kind != .None { return false, cerr }
				knd := tape.Kind.Object if c_is_obj else tape.Kind.Array
				sp_c := u16(min(sub_cc, u32(tape.MAX_CHILDREN))) | (tape.CONTAINER_PARTIAL if sub_cc > 0 else u16(0))
				vidx, verr := emit_tree_node(out_nodes, {lo = 0, n = 1, kind = knd, role = .Value, spelling = sp_c}, max_nodes)
				if verr.kind != .None { return false, verr }
				if sub_cc >= u32(tape.MAX_CHILDREN) {
					if _, aerr := append(out_counts, tape.Child_Count{node = tape.Node_Index(vidx), count = sub_cc}); aerr != nil {
						return false, ierr(.Out_Of_Memory, "scan tree counts")
					}
				}
				for &e in edges {
					if ferr := emit_fail_paths(answers, demand, e.to, tape.step_refused(knd), u64(arr_depth), tape.Node_Index(vidx), tape.Node_Index(vidx)); ferr.kind != .None {
						return false, ferr
					}
				}
				if sub_cc > 0 {
					if sk_err := skip_container_subtree(tree, str_raw, dict_nodes, dict_n, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, sub_cc, c_is_obj, max_depth_rem, &tmp, allocator, CHECK_UTF8, false); sk_err.kind != .None {
						return false, sk_err
					}
				}
			}
			pos, ni, ci, str_cur, bin_cur, num_cur = tmp.pos, tmp.ni, tmp.ci, tmp.str_cur, tmp.bin_cur, tmp.num_cur
			reload_out(out_raw, ans_raw, answers, &out_p, &out_len, &out_cap, &ans_p, &ans_len, &ans_cap, fast_ans, &ans_inline)
			continue
		}

		if intrinsics.expect(out_len >= max_n_i, false) { return false, limit_err(.Nodes, "scan tree nodes") }
		if intrinsics.expect(out_len >= out_cap, false) {
			sync_out(out_raw, ans_raw, answers, out_len, ans_len, fast_ans, ans_inline)
			if docbuf.grow_for(out_nodes, 1) != nil { return false, ierr(.Out_Of_Memory, "scan tree nodes") }
			reload_out(out_raw, ans_raw, answers, &out_p, &out_len, &out_cap, &ans_p, &ans_len, &ans_cap, fast_ans, &ans_inline)
		}
		obj_out := u32(out_len)
		out_p[out_len] = {lo = 0, n = 1, kind = .Object, role = .Value, spelling = u16(min(cc, u32(tape.MAX_CHILDREN)))}
		out_len += 1
		if intrinsics.expect(cc >= u32(tape.MAX_CHILDREN), false) {
			if _, aerr := append(out_counts, tape.Child_Count{node = tape.Node_Index(obj_out), count = cc}); aerr != nil {
				return false, ierr(.Out_Of_Memory, "scan tree counts")
			}
		}
		if cc > 0 && intrinsics.expect(arr_depth >= max_depth, false) {
			return false, limit_err(.Depth, "max_depth", u64(pos))
		}

		seen_lo := u64(0)
		rem_edges := u32(dn.names)
		skipped_any := false

		for _ in 0 ..< cc {
			if intrinsics.expect(pos >= tlen, false) { return false, ierr(.Bad_Stream, "tree truncated", u64(pos)) }
			if intrinsics.expect(ni >= node_count, false) { return false, ierr(.Bad_Stream, "tree node overflow", u64(pos)) }
			kop := tree_p[pos]; pos += 1

			key_tok: tape.Node
			key_dict_id := -1
			rel := -1
			if intrinsics.expect(kop <= OP_KEY_DICT_MAX, true) {
				if intrinsics.expect(u32(kop) >= dict_n, false) { return false, ierr(.Bad_Data, "key dict id", u64(pos)) }
				ni += 1
				rel = (0 if i32(kop) == single_kop else -1) if single_kop >= 0 else int(dict_row_p[kop])
				if intrinsics.expect(rel < 0, true) {
					skipped_any = true
					if intrinsics.expect(pos >= tlen, false) { return false, ierr(.Bad_Stream, "tree truncated", u64(pos)) }
					if intrinsics.expect(ni >= node_count, false) { return false, ierr(.Bad_Stream, "tree node overflow", u64(pos)) }
					op := tree_p[pos]; pos += 1
					if op >= OP_VAL_STR_LEN_LO && op <= OP_VAL_STR_LEN_HI {
						l := u64(op - OP_VAL_STR_LEN_LO) + 1
						if intrinsics.expect(l > str_end - str_cur, false) { return false, ierr(.Bad_Stream, "short str", u64(pos)) }
						str_cur += l
						when CHECK_UTF8 {
							if !utf8_boundary_ok(str_raw, str_cur - str_base, str_end - str_base) { return false, ierr(.Bad_Utf8, "short str utf8 boundary", u64(pos)) }
						}
						ni += 1
					} else {
						switch op {
						case OP_VAL_STR_VAR:
							if intrinsics.expect(pos >= tlen, false) { return false, ierr(.Bad_Stream, "str var", u64(pos)) }
							b0 := tree_p[pos]
							l: u64
							if intrinsics.expect(b0 < 0x80, true) {
								pos += 1
								l = u64(b0)
							} else {
								var_ok: bool
								l, pos, var_ok = read_uvarint_slow(tree, pos)
								if !var_ok || l > u64(max(u32)) { return false, ierr(.Bad_Stream, "str var", u64(pos)) }
							}
							if intrinsics.expect(l > str_end - str_cur, false) { return false, ierr(.Bad_Stream, "str var", u64(pos)) }
							str_cur += l
							when CHECK_UTF8 {
								if !utf8_boundary_ok(str_raw, str_cur - str_base, str_end - str_base) { return false, ierr(.Bad_Utf8, "str utf8 boundary", u64(pos)) }
							}
							ni += 1
						case OP_VAL_STR_DICT_U8:
							if intrinsics.expect(pos >= tlen, false) { return false, ierr(.Bad_Stream, "str dict u8", u64(pos)) }
							id := u32(tree_p[pos]); pos += 1
							if intrinsics.expect(id >= dict_n, false) { return false, ierr(.Bad_Data, "str dict id", u64(pos)) }
							ni += 1
						case OP_VAL_I32, OP_VAL_F32:
							if intrinsics.expect(num_end - num_cur < 4, false) { return false, ierr(.Bad_Stream, "num32", u64(pos)) }
							num_cur += 4; ni += 1
						case OP_VAL_I64, OP_VAL_U64, OP_VAL_F64:
							if intrinsics.expect(num_end - num_cur < 8, false) { return false, ierr(.Bad_Stream, "num64", u64(pos)) }
							num_cur += 8; ni += 1
						case OP_VAL_NULL, OP_VAL_FALSE, OP_VAL_TRUE, OP_VAL_STR_EMPTY:
							ni += 1
						case:
							tmp := Scan_Cursor{pos, ni, ci, str_cur, bin_cur, num_cur}
							if sk_err := skip_val_op_cursor(op, tree, str_raw, dict_nodes, dict_n, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, max_depth_rem, &tmp, allocator, CHECK_UTF8, false); sk_err.kind != .None {
								return false, sk_err
							}
							pos, ni, ci, str_cur, bin_cur, num_cur = tmp.pos, tmp.ni, tmp.ci, tmp.str_cur, tmp.bin_cur, tmp.num_cur
						}
					}
					continue
				}
				key_tok = dict_p[kop]
				key_dict_id = int(kop)
			} else {
				// Cold non-inline key decode via `tmp` so hot cursors stay in registers.
				tmp := Scan_Cursor{pos, ni, ci, str_cur, bin_cur, num_cur}
				kerr: Error
				key_tok, key_dict_id, kerr = decode_key_op(kop, tree, &tmp.pos, dict_nodes, dict_n, doc_src, str_raw, str_base, &tmp.str_cur, str_end, str_ascii_flag, &tmp.bin_cur, bin_end, &tmp.num_cur, num_end, CHECK_UTF8, false, false)
				if kerr.kind != .None { return false, kerr }
				tmp.ni += 1
				if key_dict_id >= 0 {
					rel = int(dict_row_p[key_dict_id])
				} else {
					rel = match_non_dict_key(file_data, st, copy_ctx, dn, edges, key_tok, key_dict_id, BORROW)
				}
				if rel < 0 {
					skipped_any = true
					if sk_err := skip_val_with_cursor(tree, str_raw, dict_nodes, dict_n, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, max_depth_rem, &tmp, allocator, CHECK_UTF8, false); sk_err.kind != .None {
						return false, sk_err
					}
					pos, ni, ci, str_cur, bin_cur, num_cur = tmp.pos, tmp.ni, tmp.ci, tmp.str_cur, tmp.bin_cur, tmp.num_cur
					continue
				}
				pos, ni, ci, str_cur, bin_cur, num_cur = tmp.pos, tmp.ni, tmp.ci, tmp.str_cur, tmp.bin_cur, tmp.num_cur
			}

			// Matched key edge.
			bit := u64(1) << uint(rel)
			if intrinsics.expect((seen_lo & bit) != 0, false) {
				if doc_dups == .First {
					skipped_any = true
					tmp := Scan_Cursor{pos, ni, ci, str_cur, bin_cur, num_cur}
					if sk_err := skip_val_with_cursor(tree, str_raw, dict_nodes, dict_n, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, max_depth_rem, &tmp, allocator, CHECK_UTF8, false); sk_err.kind != .None {
						return false, sk_err
					}
					pos, ni, ci, str_cur, bin_cur, num_cur = tmp.pos, tmp.ni, tmp.ci, tmp.str_cur, tmp.bin_cur, tmp.num_cur
					continue
				} else if doc_dups == .Last {
					sync_out(out_raw, ans_raw, answers, out_len, ans_len, fast_ans, ans_inline)
					return false, {}
				} else {
					return false, ierr(.Bad_Data, "duplicate key under dups=.Refuse")
				}
			}
			seen_lo |= bit
			rem_edges -= 1

			if intrinsics.expect(pos >= tlen, false) { return false, ierr(.Bad_Stream, "tree truncated", u64(pos)) }
			if intrinsics.expect(ni >= node_count, false) { return false, ierr(.Bad_Stream, "tree node overflow", u64(pos)) }
			op := tree_p[pos]; pos += 1

			// Inline register-only decode for common scalar values (zero `Error{}` construction on success).
			vtok: tape.Node
			vdict := -1
			decoded := true
			if op >= OP_VAL_STR_LEN_LO && op <= OP_VAL_STR_LEN_HI {
				l := u64(op - OP_VAL_STR_LEN_LO) + 1
				if intrinsics.expect(l > str_end - str_cur, false) { return false, ierr(.Bad_Stream, "short str", u64(pos)) }
				lo := str_cur
				str_cur += l
				when CHECK_UTF8 {
					if !utf8_boundary_ok(str_raw, lo - str_base, str_end - str_base) || !utf8_boundary_ok(str_raw, str_cur - str_base, str_end - str_base) {
						return false, ierr(.Bad_Utf8, "short str utf8 boundary", u64(pos))
					}
				}
				vtok = {lo = lo, n = u32(l), kind = .String, role = .Value, spelling = str_ascii_flag}
			} else {
				switch op {
				case OP_VAL_I32:
					if intrinsics.expect(num_end - num_cur < 4, false) { return false, ierr(.Bad_Stream, "i32", u64(pos)) }
					lo := num_cur; num_cur += 4
					vtok = {lo = lo, n = 4, kind = .Number, role = .Value, spelling = NUM_I32}
				case OP_VAL_F32:
					if intrinsics.expect(num_end - num_cur < 4, false) { return false, ierr(.Bad_Stream, "f32", u64(pos)) }
					lo := num_cur; num_cur += 4
					vtok = {lo = lo, n = 4, kind = .Number, role = .Value, spelling = NUM_F32}
				case OP_VAL_I64:
					if intrinsics.expect(num_end - num_cur < 8, false) { return false, ierr(.Bad_Stream, "i64", u64(pos)) }
					lo := num_cur; num_cur += 8
					vtok = {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_I64}
				case OP_VAL_U64:
					if intrinsics.expect(num_end - num_cur < 8, false) { return false, ierr(.Bad_Stream, "u64", u64(pos)) }
					lo := num_cur; num_cur += 8
					vtok = {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_U64}
				case OP_VAL_F64:
					if intrinsics.expect(num_end - num_cur < 8, false) { return false, ierr(.Bad_Stream, "f64", u64(pos)) }
					lo := num_cur; num_cur += 8
					vtok = {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_F64}
				case OP_VAL_STR_DICT_U8:
					if intrinsics.expect(pos >= tlen, false) { return false, ierr(.Bad_Stream, "str dict u8", u64(pos)) }
					id := u32(tree_p[pos]); pos += 1
					if intrinsics.expect(id >= dict_n, false) { return false, ierr(.Bad_Data, "str dict id", u64(pos)) }
					vtok = dict_p[id]; vtok.role = .Value
					vdict = int(id)
				case OP_VAL_STR_VAR:
					if intrinsics.expect(pos >= tlen, false) { return false, ierr(.Bad_Stream, "str var", u64(pos)) }
					b0 := tree_p[pos]
					l: u64
					if intrinsics.expect(b0 < 0x80, true) {
						pos += 1
						l = u64(b0)
					} else {
						var_ok: bool
						l, pos, var_ok = read_uvarint_slow(tree, pos)
						if !var_ok || l > u64(max(u32)) { return false, ierr(.Bad_Stream, "str var", u64(pos)) }
					}
					if intrinsics.expect(l > str_end - str_cur, false) { return false, ierr(.Bad_Stream, "str var", u64(pos)) }
					lo := str_cur; str_cur += l
					when CHECK_UTF8 {
						if !utf8_boundary_ok(str_raw, lo - str_base, str_end - str_base) || !utf8_boundary_ok(str_raw, str_cur - str_base, str_end - str_base) {
							return false, ierr(.Bad_Utf8, "str utf8 boundary", u64(pos))
						}
					}
					vtok = {lo = lo, n = u32(l), kind = .String, role = .Value, spelling = str_ascii_flag}
				case OP_VAL_NULL:
					vtok = {kind = .Null, role = .Value}
				case OP_VAL_FALSE:
					vtok = {kind = .False, role = .Value}
				case OP_VAL_TRUE:
					vtok = {kind = .True, role = .Value}
				case OP_VAL_STR_EMPTY:
					vtok = {lo = 0, n = 0, kind = .String, role = .Value, spelling = tape.SPELLING_ASCII}
				case:
					decoded = false
				}
			}

			if intrinsics.expect(decoded, true) {
				ni += 1
				fk := key_tok
				fv := vtok
				when !BORROW {
					merr: Error
					fk, merr = materialize_tok(copy_ctx, key_tok, key_dict_id)
					if merr.kind != .None { return false, merr }
					fv, merr = materialize_tok(copy_ctx, vtok, vdict)
					if merr.kind != .None { return false, merr }
				} else {
					_ = vdict
				}
				if intrinsics.expect(out_len + 2 > max_n_i, false) { return false, limit_err(.Nodes, "scan tree nodes") }
				if intrinsics.expect(out_len + 2 > out_cap, false) {
					sync_out(out_raw, ans_raw, answers, out_len, ans_len, fast_ans, ans_inline)
					if docbuf.grow_for(out_nodes, 2) != nil { return false, ierr(.Out_Of_Memory, "scan tree nodes") }
					reload_out(out_raw, ans_raw, answers, &out_p, &out_len, &out_cap, &ans_p, &ans_len, &ans_cap, fast_ans, &ans_inline)
				}
				vidx := tape.Node_Index(out_len + 1)
				out_p[out_len] = fk
				out_p[out_len + 1] = fv
				out_len += 2

				if fast_single_ans && intrinsics.expect(ans_len < ans_cap, true) {
					ans_p[ans_len] = {node = vidx, path = single_end_path, outcome = .Found}
					ans_len += 1
				} else if fast_ans {
					to := single_to if single_kop >= 0 else edges_p[rel].to
					edn := &demand.nodes[to]
					for p in demand.ends[edn.ends:][:edn.n_ends] {
						if intrinsics.expect(ans_len >= ans_cap, false) {
							sync_out(out_raw, ans_raw, answers, out_len, ans_len, fast_ans, ans_inline)
							if ans_inline {
								if perr := ans_push(answers, {node = vidx, path = p, outcome = .Found}); perr.kind != .None { return false, perr }
							} else {
								if docbuf.grow_for(&answers.heap, 1) != nil { return false, ierr(.Out_Of_Memory, "scan tree answer") }
								(([^]Tree_Ans)(ans_raw.data))[ans_raw.len] = {node = vidx, path = p, outcome = .Found}
								ans_raw.len += 1
							}
							reload_out(out_raw, ans_raw, answers, &out_p, &out_len, &out_cap, &ans_p, &ans_len, &ans_cap, fast_ans, &ans_inline)
						} else {
							ans_p[ans_len] = {node = vidx, path = p, outcome = .Found}
							ans_len += 1
						}
					}
				} else {
					to := single_to if single_kop >= 0 else edges_p[rel].to
					if eerr := emit_end_paths(answers, demand, to, vidx); eerr.kind != .None { return false, eerr }
				}
			} else {
				sync_out(out_raw, ans_raw, answers, out_len, ans_len, fast_ans, ans_inline)
				tmp := Scan_Cursor{pos, ni, ci, str_cur, bin_cur, num_cur}
				if rerr := decode_flat_rare_value(op, a, doc_src, str_base, str_end, bin_end, num_end, str_ascii_flag, key_tok, key_dict_id, rel, max_depth_rem, &tmp, BORROW, CHECK_UTF8); rerr.kind != .None {
					return false, rerr
				}
				pos, ni, ci, str_cur, bin_cur, num_cur = tmp.pos, tmp.ni, tmp.ci, tmp.str_cur, tmp.bin_cur, tmp.num_cur
				reload_out(out_raw, ans_raw, answers, &out_p, &out_len, &out_cap, &ans_p, &ans_len, &ans_cap, fast_ans, &ans_inline)
			}
		}

		out_p[obj_out].n = u32(out_len) - obj_out
		if skipped_any {
			out_p[obj_out].spelling |= tape.CONTAINER_PARTIAL
		}
		if intrinsics.expect(rem_edges > 0, false) {
			sync_out(out_raw, ans_raw, answers, out_len, ans_len, fast_ans, ans_inline)
			if rerr := record_obj_missing(obj_dnode, obj_out, seen_lo, 0, nil, demand, obj_depth, answers, missing, miss_names); rerr.kind != .None {
				return false, rerr
			}
			reload_out(out_raw, ans_raw, answers, &out_p, &out_len, &out_cap, &ans_p, &ans_len, &ans_cap, fast_ans, &ans_inline)
		}
	}

	sync_out(out_raw, ans_raw, answers, out_len, ans_len, fast_ans, ans_inline)
	a.sc^ = {pos, ni, ci, str_cur, bin_cur, num_cur}
	return true, {}
}

@(private = "file", cold)
unwind_early_stop :: #force_no_inline proc "contextless" (
	out_nodes: []tape.Node,
	cur: Tree_Scan_Frame,
	sp: int,
	stack_inline: []Tree_Scan_Frame,
	stack_heap: []Tree_Scan_Frame,
) #no_bounds_check {
	out_nodes[cur.out_node].n = u32(len(out_nodes)) - cur.out_node
	if cur.orig_rem > 0 {
		out_nodes[cur.out_node].spelling |= tape.CONTAINER_PARTIAL
	}
	for i := sp - 2; i >= 0; i -= 1 {
		uf := stack_inline[i] if i < 64 else stack_heap[i - 64]
		out_nodes[uf.out_node].n = u32(len(out_nodes)) - uf.out_node
		if uf.orig_rem > 0 {
			out_nodes[uf.out_node].spelling |= tape.CONTAINER_PARTIAL
		}
	}
}

@(private)
scan_tree_walk :: #force_no_inline proc(
	file_data: []u8,
	st: Tree_Streams,
	node_count, count_overflow: u32,
	allow_dates, allow_tmpls: bool,
	doc_dups: tape.Duplicates,
	demand: ^tape.Demand,
	guide_infos: []Guide_Info,
	dict_edge: []i16,
	dict_nodes: []tape.Node,
	dict_count_val: u32,
	copy_ctx: ^Tree_Copy_Ctx,
	out_nodes: ^[dynamic]tape.Node,
	out_counts: ^[dynamic]tape.Child_Count,
	answers: ^Tree_Ans_Buf,
	kept: ^[dynamic]Tree_Kept,
	missing: ^[dynamic]Tree_Miss,
	miss_names: ^[dynamic]u8,
	seen_bits: ^[dynamic]bool,
	can_stop: bool,
	lim: Load_Limits,
	allocator: runtime.Allocator,
	$BORROW: bool,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
) -> (handled: bool, stopped: bool, err: Error) #no_bounds_check {
	stack_inline: [64]Tree_Scan_Frame = ---
	stack_heap: [dynamic]Tree_Scan_Frame
	stack_heap.allocator = allocator
	defer if cap(stack_heap) > 0 { delete(stack_heap) }

	tree := st.tree_raw
	tlen := len(tree)
	str_raw := st.strings_raw
	str_base := st.strings_off when BORROW else u64(0)
	bin_base := st.bytes_off when BORROW else u64(0)
	num_base := st.nums_off when BORROW else u64(0)
	str_end := str_base + u64(len(str_raw))
	bin_end := bin_base + u64(len(st.bytes_raw))
	num_end := num_base + u64(len(st.nums_raw))
	sc := Scan_Cursor{str_cur = str_base, bin_cur = bin_base, num_cur = num_base}
	str_ascii_flag := u16(0) if (CHECK_UTF8 && !LAZY_UTF8) else tape.SPELLING_ASCII
	doc_src := file_data if BORROW else str_raw
	dict_edge_p := raw_data(dict_edge)
	dnodes_p := raw_data(demand.nodes)
	edges_p := raw_data(demand.edges)

	sp := 0
	cur: Tree_Scan_Frame
	unsettled_guides := 0

	for {
		pushed := false
		step_done: {
			key_tok: tape.Node
			key_dict_id := -1
			val_dnode := u32(0)
			val_is_end := false
			val_emit_key := false

			if sp > 0 {
				if cur.is_obj {
					if intrinsics.expect(sc.pos >= tlen, false) { return false, false, ierr(.Bad_Stream, "tree truncated", u64(sc.pos)) }
					if intrinsics.expect(sc.ni >= node_count, false) { return false, false, ierr(.Bad_Stream, "tree node overflow", u64(sc.pos)) }
					kop := tree[sc.pos]; sc.pos += 1
					kerr: Error
					key_tok, key_dict_id, kerr = decode_key_op(kop, tree, &sc.pos, dict_nodes, dict_count_val, doc_src, str_raw, str_base, &sc.str_cur, str_end, str_ascii_flag, &sc.bin_cur, bin_end, &sc.num_cur, num_end, CHECK_UTF8, LAZY_UTF8, false)
					if kerr.kind != .None { return false, false, kerr }
					sc.ni += 1

					dn := &dnodes_p[cur.dnode]
					matched_rel := -1
					if key_dict_id >= 0 && cur.dict_base >= 0 {
						matched_rel = int(dict_edge_p[int(cur.dict_base) + key_dict_id])
					} else {
						matched_rel = match_non_dict_key(file_data, st, copy_ctx, dn, edges_p[dn.edges:][:dn.n_edges], key_tok, key_dict_id, BORROW)
					}
					if matched_rel >= 0 && cur.has_all {
						return false, false, {}
					}
					if matched_rel >= 0 {
						if frame_edge_seen(cur.seen_lo, cur.seen_heap_off, seen_bits[:], matched_rel) {
							if doc_dups == .First {
								cur.skipped_any = true
								max_rem := lim.max_depth - u32(sp) if u32(sp) < lim.max_depth else u32(0)
								if serr := skip_val_with_cursor(tree, str_raw, dict_nodes, dict_count_val, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, max_rem, &sc, allocator, CHECK_UTF8, LAZY_UTF8); serr.kind != .None {
									return false, false, serr
								}
								break step_done
							} else if doc_dups == .Last {
								return false, false, {}
							} else {
								return false, false, ierr(.Bad_Data, "duplicate key under dups=.Refuse")
							}
						}
						frame_edge_mark(&cur.seen_lo, cur.seen_heap_off, seen_bits[:], matched_rel)
						if cur.rem_edges > 0 {
							cur.rem_edges -= 1
							if cur.rem_edges == 0 && !cur.has_all && !cur.settled {
								cur.settled = true
								unsettled_guides -= 1
							}
						}
						to := edges_p[dn.edges + u32(matched_rel)].to
						val_dnode = to
						val_is_end = dnodes_p[to].n_ends > 0
						val_emit_key = true
					} else if cur.has_all {
						val_dnode = cur.all_to
						val_is_end = cur.all_is_end
						val_emit_key = true
					} else {
						cur.skipped_any = true
						max_rem := lim.max_depth - u32(sp) if u32(sp) < lim.max_depth else u32(0)
						if serr := skip_val_with_cursor(tree, str_raw, dict_nodes, dict_count_val, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, max_rem, &sc, allocator, CHECK_UTF8, LAZY_UTF8); serr.kind != .None {
							return false, false, serr
						}
						break step_done
					}
				} else {
					if cur.simple_all {
						val_dnode = cur.all_to
						val_is_end = cur.all_is_end
					} else {
						dn := &dnodes_p[cur.dnode]
						elem_u64 := u64(cur.elem_idx)
						match_count := 0
						match_to := u32(0)
						for i in 0 ..< int(dn.n_edges) {
							e := edges_p[dn.edges + u32(i)]
							hit := false
							#partial switch s in e.step {
							case tape.All:   hit = true
							case tape.Index: hit = u64(i64(s)) == elem_u64
							case tape.Slice: hit = cur.orig_count > 0 && tape.slice_takes(s, elem_u64, u64(cur.orig_count))
							}
							if hit {
								match_count += 1
								match_to = e.to
							}
						}
						if match_count > 1 { return false, false, {} }
						if match_count == 1 {
							val_dnode = match_to
							val_is_end = dnodes_p[match_to].n_ends > 0
						} else {
							cur.skipped_any = true
							max_rem := lim.max_depth - u32(sp) if u32(sp) < lim.max_depth else u32(0)
							if serr := skip_val_with_cursor(tree, str_raw, dict_nodes, dict_count_val, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, max_rem, &sc, allocator, CHECK_UTF8, LAZY_UTF8); serr.kind != .None {
								return false, false, serr
							}
							break step_done
						}
					}
				}
			}

			if val_emit_key {
				if _, eerr := emit_tok(copy_ctx, out_nodes, key_tok, key_dict_id, lim.max_nodes, BORROW); eerr.kind != .None {
					return false, false, eerr
				}
			}

			if intrinsics.expect(sc.pos >= tlen, false) { return false, false, ierr(.Bad_Stream, "tree truncated", u64(sc.pos)) }
			if intrinsics.expect(sc.ni >= node_count, false) { return false, false, ierr(.Bad_Stream, "tree node overflow", u64(sc.pos)) }
			op := tree[sc.pos]; sc.pos += 1
			vtok, vdict, is_c, derr := decode_scalar_fast(op, tree, doc_src, str_raw, dict_nodes, dict_count_val, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, &sc.pos, &sc.str_cur, &sc.bin_cur, &sc.num_cur, str_ascii_flag, CHECK_UTF8, LAZY_UTF8)
			if derr.kind != .None { return false, false, derr }

			if !is_c {
				sc.ni += 1
				val_out_idx, eerr := emit_tok(copy_ctx, out_nodes, vtok, vdict, lim.max_nodes, BORROW)
				if eerr.kind != .None { return false, false, eerr }
				if val_is_end {
					if eerr2 := emit_end_paths(answers, demand, val_dnode, tape.Node_Index(val_out_idx)); eerr2.kind != .None {
						return false, false, eerr2
					}
				} else {
					dn := &dnodes_p[val_dnode]
					owner := tape.Node_Index(cur.out_node) if sp > 0 else tape.NO_NODE
					for &e in demand.edges[dn.edges:][:dn.n_edges] {
						if ferr := emit_fail_paths(answers, demand, e.to, tape.step_refused(vtok.kind), u64(sp), tape.Node_Index(val_out_idx), owner); ferr.kind != .None {
							return false, false, ferr
						}
					}
				}
				if sp > 0 && !cur.is_obj && cur.is_partial_array {
					if _, aerr := append(kept, Tree_Kept{node = tape.Node_Index(val_out_idx), index = cur.elem_idx}); aerr != nil {
						return false, false, ierr(.Out_Of_Memory, "scan tree kept")
					}
				}
			} else {
				c_is_obj, cc, cerr := open_container_checked(op, tree, node_count, count_overflow, &sc.pos, &sc.ni, &sc.ci)
				if cerr.kind != .None { return false, false, cerr }
				knd := tape.Kind.Object if c_is_obj else tape.Kind.Array
				val_out_idx, eerr := emit_tree_node(out_nodes, {lo = 0, n = 1, kind = knd, role = .Value, spelling = u16(min(cc, u32(tape.MAX_CHILDREN)))}, lim.max_nodes)
				if eerr.kind != .None { return false, false, eerr }
				if cc >= u32(tape.MAX_CHILDREN) {
					if _, aerr := append(out_counts, tape.Child_Count{node = tape.Node_Index(val_out_idx), count = cc}); aerr != nil {
						return false, false, ierr(.Out_Of_Memory, "scan tree counts")
					}
				}
				if sp > 0 && !cur.is_obj && cur.is_partial_array {
					if _, aerr := append(kept, Tree_Kept{node = tape.Node_Index(val_out_idx), index = cur.elem_idx}); aerr != nil {
						return false, false, ierr(.Out_Of_Memory, "scan tree kept")
					}
				}

				if val_is_end {
					if eerr2 := emit_end_paths(answers, demand, val_dnode, tape.Node_Index(val_out_idx)); eerr2.kind != .None {
						return false, false, eerr2
					}
					if cc > 0 {
						max_rem := lim.max_depth - u32(sp) if u32(sp) < lim.max_depth else u32(0)
						if kw_err := keep_whole_container_subtree(file_data, st, dict_nodes, dict_count_val, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, val_out_idx, cc, c_is_obj, max_rem, copy_ctx, out_nodes, out_counts, lim.max_nodes, &sc, allocator, BORROW, CHECK_UTF8, LAZY_UTF8); kw_err.kind != .None {
							return false, false, kw_err
						}
					}
				} else {
					dn := &dnodes_p[val_dnode]
					owner := tape.Node_Index(cur.out_node) if sp > 0 else tape.NO_NODE
					enters := false
					for &e in demand.edges[dn.edges:][:dn.n_edges] {
						if tape.step_enters(e.step, knd) {
							enters = true
						} else {
							if ferr := emit_fail_paths(answers, demand, e.to, tape.step_refused(knd), u64(sp), tape.Node_Index(val_out_idx), owner); ferr.kind != .None {
								return false, false, ferr
							}
						}
					}
					// Emit OOB array `tape.Index` misses upfront so `stop_early` never drops them.
					if !c_is_obj && dn.indexes > 0 {
						if merr := emit_oob_array_misses(answers, demand, val_dnode, val_out_idx, cc, u64(sp + 1)); merr.kind != .None {
							return false, false, merr
						}
					}
					if cc > 0 {
						if !enters {
							max_rem := lim.max_depth - u32(sp) if u32(sp) < lim.max_depth else u32(0)
							if sk_err := skip_container_subtree(tree, str_raw, dict_nodes, dict_count_val, node_count, count_overflow, allow_dates, allow_tmpls, str_base, str_end, bin_end, num_end, cc, c_is_obj, max_rem, &sc, allocator, CHECK_UTF8, LAZY_UTF8); sk_err.kind != .None {
								return false, false, sk_err
							}
							out_nodes[val_out_idx].n = u32(len(out_nodes^)) - val_out_idx
							out_nodes[val_out_idx].spelling |= tape.CONTAINER_PARTIAL
						} else if !c_is_obj && !LAZY_UTF8 && !can_stop && guide_infos[val_dnode].simple_all && !guide_infos[val_dnode].all_is_end && guide_infos[guide_infos[val_dnode].all_to].flat_obj_leaf {
							if u32(sp) >= lim.max_depth {
								return false, false, limit_err(.Depth, "max_depth", u64(sc.pos))
							}
							obj_dn := guide_infos[val_dnode].all_to
							ogi := guide_infos[obj_dn]
							dict_row := dict_edge[int(ogi.dict_slot) * int(dict_count_val) :][:int(dict_count_val)]
							fargs := Flat_Scan_Args {
								file_data      = file_data,
								st             = st,
								node_count     = node_count,
								count_overflow = count_overflow,
								allow_dates    = allow_dates,
								allow_tmpls    = allow_tmpls,
								doc_dups       = doc_dups,
								demand         = demand,
								obj_dnode      = obj_dn,
								dict_row       = dict_row,
								dict_nodes     = dict_nodes,
								dict_n         = dict_count_val,
								arr_cc         = cc,
								arr_out_idx    = val_out_idx,
								arr_depth      = u32(sp + 1),
								max_nodes      = lim.max_nodes,
								max_depth      = lim.max_depth,
								copy_ctx       = copy_ctx,
								out_nodes      = out_nodes,
								out_counts     = out_counts,
								answers        = answers,
								missing        = missing,
								miss_names     = miss_names,
								sc             = &sc,
								allocator      = allocator,
							}
							fg_ok, fg_err := scan_flat_obj_array(&fargs, BORROW, CHECK_UTF8)
							if fg_err.kind != .None { return false, false, fg_err }
							if !fg_ok { return false, false, {} }
							out_nodes[val_out_idx].n = u32(len(out_nodes^)) - val_out_idx
						} else {
							if u32(sp) >= lim.max_depth {
								return false, false, limit_err(.Depth, "max_depth", u64(sc.pos))
							}
							if sp > 0 {
								slot := sp - 1
								if slot < 64 {
									stack_inline[slot] = cur
								} else {
									if _, aerr := append(&stack_heap, cur); aerr != nil { return false, false, ierr(.Out_Of_Memory, "scan tree stack") }
								}
							}
							sp += 1
							gi := guide_infos[val_dnode]
							cur = {
								is_obj     = c_is_obj,
								orig_rem   = cc,
								orig_count = cc,
								out_node   = val_out_idx,
								dnode      = val_dnode,
								has_all    = gi.has_all,
								simple_all = gi.simple_all,
								all_to     = gi.all_to,
								all_is_end = gi.all_is_end,
								dict_base  = i32(gi.dict_slot) * i32(dict_count_val) if gi.dict_slot >= 0 else -1,
							}
							if c_is_obj {
								if dn.n_edges > 64 {
									off := len(seen_bits^)
									if aerr := resize(seen_bits, off + int(dn.n_edges)); aerr != nil {
										return false, false, ierr(.Out_Of_Memory, "scan seen bits")
									}
									cur.seen_heap_off = u32(off + 1)
								}
								cur.rem_edges = gi.name_count
								cur.settled = cur.rem_edges == 0 && !gi.has_all
							} else {
								p, stop_idx := guide_array_is_partial(dn, demand, cc)
								cur.is_partial_array = p
								cur.stop_elem_idx = stop_idx
								cur.settled = stop_idx == 0
							}
							if !cur.settled {
								unsettled_guides += 1
							}
							pushed = true
						}
					} else if enters && c_is_obj && guide_infos[val_dnode].name_count > 0 {
						if rerr := record_obj_missing(val_dnode, val_out_idx, 0, 0, nil, demand, u64(sp + 1), answers, missing, miss_names); rerr.kind != .None {
							return false, false, rerr
						}
					}
				}
			}
		}

		if pushed { continue }
		if intrinsics.expect(sp == 0, false) { break }

		cur.orig_rem -= 1
		cur.elem_idx += 1
		if !cur.is_obj && !cur.settled && cur.elem_idx >= cur.stop_elem_idx {
			cur.settled = true
			unsettled_guides -= 1
		}
		if intrinsics.expect(cur.orig_rem > 0, true) {
			if can_stop && unsettled_guides == 0 {
				unwind_early_stop(out_nodes[:], cur, sp, stack_inline[:], stack_heap[:])
				return true, true, {}
			}
			continue
		}

		for {
			out_nodes[cur.out_node].n = u32(len(out_nodes^)) - cur.out_node
			if !cur.settled {
				unsettled_guides -= 1
			}
			if cur.is_obj && cur.rem_edges > 0 {
				if rerr := record_obj_missing(cur.dnode, cur.out_node, cur.seen_lo, cur.seen_heap_off, seen_bits[:], demand, u64(sp), answers, missing, miss_names); rerr.kind != .None {
					return false, false, rerr
				}
			}
			if cur.skipped_any {
				out_nodes[cur.out_node].spelling |= tape.CONTAINER_PARTIAL
			}
			sp -= 1
			if sp == 0 { break }
			pslot := sp - 1
			cur = stack_inline[pslot] if pslot < 64 else pop(&stack_heap)
			cur.orig_rem -= 1
			cur.elem_idx += 1
			if !cur.is_obj && !cur.settled && cur.elem_idx >= cur.stop_elem_idx {
				cur.settled = true
				unsettled_guides -= 1
			}
			if cur.orig_rem > 0 {
				if can_stop && unsettled_guides == 0 {
					unwind_early_stop(out_nodes[:], cur, sp, stack_inline[:], stack_heap[:])
					return true, true, {}
				}
				break
			}
		}
		if sp == 0 { break }
	}

	if sc.pos != tlen || sc.ni != node_count || sc.ci != count_overflow ||
	   sc.str_cur != str_end || sc.bin_cur != bin_end || sc.num_cur != num_end {
		return false, false, ierr(.Bad_Stream, "tree trailing or unconsumed bytes")
	}
	return true, false, {}
}
