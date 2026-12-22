package bstury

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Demand-driven preorder subtree-skipping scanner for `STREAM_TREE`.
//
// - Pre-classifies `Demand_Node`s (`Guide_Info`) and pre-matches `STREAM_DICT` keys into a flat
//   `dict_edge` lookup table once before walking.
// - Pre-rebases stream cursors (`str_cur`, `bin_cur`, `num_cur`) when `$BORROW == true` so emitted
//   tokens are directly file-relative without rebasing.
// - Matched `.Keep_Whole` containers copy via `keep_whole_container_subtree` directly (so `stop_early`
//   can never truncate a matched container).
// - OOB array `tape.Index` `.Missing` answers are emitted on array open (so `stop_early` never drops them).
// - Uses inline fixed-size buffers (`dict_nodes`, `dict_copied`, `guide_infos`, `dict_edge`, `pcounts`,
//   128-entry `Tree_Ans_Buf`) and zero-copy adoption of `out_nodes`, `out_counts`, and `owned_src`.

@(private)
can_scan_tree_fast :: proc "contextless" (
	demand: ^tape.Demand,
	doc_dups: tape.Duplicates,
	has_facts: bool,
	has_markup_ns: bool,
) -> bool {
	if demand == nil || len(demand.nodes) == 0 || demand.deep || demand.deep_back || demand.limited {
		return false
	}
	if demand.facts && (has_facts || has_markup_ns) {
		return false
	}
	if doc_dups == .All || doc_dups == .Group {
		return false
	}
	root := &demand.nodes[0]
	if root.n_ends > 0 || root.n_edges == 0 || root.descend != 0 {
		return false
	}
	for &dn in demand.nodes {
		if dn.descend != 0 {
			return false
		}
		if dn.n_ends > 0 && dn.n_edges > 0 {
			return false
		}
		for &e in demand.edges[dn.edges:][:dn.n_edges] {
			switch s in e.step {
			case tape.Name:
			case tape.All:
				if s.limit > 0 { return false }
			case tape.Index:
				if i64(s) < 0 { return false }
			case tape.Slice:
				if s.lo < 0 || s.limit > 0 { return false }
				if hi, bounded := s.hi.?; bounded && hi < 0 { return false }
			case tape.Descend:
				return false
			}
		}
	}
	for &p in demand.paths {
		if p.grain != .Whole && p.grain != .Exists {
			return false
		}
	}
	return true
}

@(private = "file")
demand_can_stop_early :: proc "contextless" (demand: ^tape.Demand, doc_dups: tape.Duplicates) -> bool {
	for &dn in demand.nodes {
		for &e in demand.edges[dn.edges:][:dn.n_edges] {
			#partial switch s in e.step {
			case tape.All:
				return false
			case tape.Slice:
				if _, bounded := s.hi.?; !bounded { return false }
			case tape.Name:
				if doc_dups != .First { return false }
			}
		}
	}
	return true
}

@(private)
Scan_Cursor :: struct {
	pos:     int,
	ni:      u32,
	ci:      u32,
	str_cur: u64,
	bin_cur: u64,
	num_cur: u64,
}

@(private)
Guide_Info :: struct {
	all_to:        u32,
	name_count:    u32,
	dict_slot:     i16,
	has_all:       bool,
	all_is_end:    bool,
	simple_all:    bool,
	flat_obj_leaf: bool,
	total_ends:    u16,
}

@(private)
Tree_Scan_Frame :: struct {
	is_obj:           bool,
	is_partial_array: bool,
	skipped_any:      bool,
	settled:          bool,
	has_all:          bool,
	simple_all:       bool,
	all_is_end:       bool,
	orig_rem:         u32,
	orig_count:       u32,
	elem_idx:         u32,
	out_node:         u32,
	dnode:            u32,
	seen_lo:          u64,
	seen_heap_off:    u32,
	rem_edges:        u32,
	stop_elem_idx:    u32,
	dict_base:        i32,
	all_to:           u32,
}

@(private)
Tree_Ans :: struct {
	node:    tape.Node_Index,
	path:    u32,
	outcome: tape.Presence,
}

@(private)
Tree_Ans_Buf :: struct {
	inline_buf: [128]Tree_Ans,
	inline_len: int,
	heap:       [dynamic]Tree_Ans,
}

@(private)
ans_push :: #force_inline proc(b: ^Tree_Ans_Buf, a: Tree_Ans) -> Error #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(&b.heap)
	if intrinsics.expect(raw.len == 0, true) {
		if intrinsics.expect(b.inline_len < 128, true) {
			b.inline_buf[b.inline_len] = a
			b.inline_len += 1
			return {}
		}
		if rerr := non_zero_reserve(&b.heap, 256); rerr != nil {
			return ierr(.Out_Of_Memory, "scan tree answer")
		}
		copy(([^]Tree_Ans)(raw.data)[:128], b.inline_buf[:128])
		raw.len = 128
	}
	if intrinsics.expect(raw.len >= raw.cap, false) {
		if gerr := docbuf.grow_for(&b.heap, 1); gerr != nil {
			return ierr(.Out_Of_Memory, "scan tree answer")
		}
	}
	(([^]Tree_Ans)(raw.data))[raw.len] = a
	raw.len += 1
	return {}
}

@(private)
ans_slice :: proc "contextless" (b: ^Tree_Ans_Buf) -> []Tree_Ans {
	if len(b.heap) > 0 {
		return b.heap[:]
	}
	return b.inline_buf[:b.inline_len]
}

@(private)
Tree_Kept :: struct {
	node:  tape.Node_Index,
	index: u32,
}

@(private)
Tree_Miss :: struct {
	node: tape.Node_Index,
	lo:   u32,
	n:    u32,
}

@(private)
Tree_Copy_Ctx :: struct {
	dict_bytes:  []u8,
	dict_src:    []tape.Node,
	dict_copied: []u64,
	strings_raw: []u8,
	bytes_raw:   []u8,
	nums_raw:    []u8,
	owned_src:   [dynamic]u8,
	max_arena:   u64,
}

@(private = "file")
copy_src_bytes :: proc(c: ^Tree_Copy_Ctx, src: []u8, align8: bool) -> (lo: u64, err: Error) {
	n := u64(len(src))
	if n == 0 {
		return 0, {}
	}
	cur := u64(len(c.owned_src))
	next := pad8(cur) if align8 else cur
	if next > c.max_arena || n > c.max_arena - next {
		return 0, limit_err(.Memory, "scan tree arena")
	}
	if next > cur {
		pad_n := int(next - cur)
		if docbuf.grow_for(&c.owned_src, pad_n) != nil {
			return 0, ierr(.Out_Of_Memory, "scan tree arena pad")
		}
		raw := (^runtime.Raw_Dynamic_Array)(&c.owned_src)
		runtime.mem_zero(raw_data(c.owned_src)[int(cur):], pad_n)
		raw.len = int(next)
	}
	if docbuf.append_bytes(&c.owned_src, src) != nil {
		return 0, ierr(.Out_Of_Memory, "scan tree arena")
	}
	return next, {}
}

@(private)
materialize_tok :: #force_inline proc(c: ^Tree_Copy_Ctx, tok: tape.Node, dict_id: int) -> (out: tape.Node, err: Error) #no_bounds_check {
	out = tok
	if dict_id >= 0 {
		if tok.kind == .String || tok.kind == .Plain {
			if tok.n == 0 {
				out.lo = 0
				return out, {}
			}
			mark := c.dict_copied[dict_id]
			if mark == 0 {
				src_lo := c.dict_src[dict_id].lo
				new_lo, cerr := copy_src_bytes(c, c.dict_bytes[int(src_lo) : int(src_lo) + int(tok.n)], false)
				if cerr.kind != .None { return {}, cerr }
				c.dict_copied[dict_id] = new_lo + 1
				out.lo = new_lo
			} else {
				out.lo = mark - 1
			}
		}
		return out, {}
	}
	if tok.n == 0 || tok.spelling & (tape.SPELLING_TEXT_KEY | tape.SPELLING_PLACED) != 0 {
		return out, {}
	}
	#partial switch tok.kind {
	case .String, .Plain:
		new_lo, cerr := copy_src_bytes(c, c.strings_raw[int(tok.lo) : int(tok.lo) + int(tok.n)], false)
		if cerr.kind != .None { return {}, cerr }
		out.lo = new_lo
	case .Bytes:
		new_lo, cerr := copy_src_bytes(c, c.bytes_raw[int(tok.lo) : int(tok.lo) + int(tok.n)], false)
		if cerr.kind != .None { return {}, cerr }
		out.lo = new_lo
	case .Number:
		if tok.spelling & tape.NUMBER_KIND == NUM_TEXT {
			new_lo, cerr := copy_src_bytes(c, c.strings_raw[int(tok.lo) : int(tok.lo) + int(tok.n)], false)
			if cerr.kind != .None { return {}, cerr }
			out.lo = new_lo
		} else {
			new_lo, cerr := copy_src_bytes(c, c.nums_raw[int(tok.lo) : int(tok.lo) + int(tok.n)], true)
			if cerr.kind != .None { return {}, cerr }
			out.lo = new_lo
		}
	}
	return out, {}
}

@(private)
emit_tree_node :: #force_inline proc(nodes: ^[dynamic]tape.Node, tok: tape.Node, max_nodes: u32) -> (idx: u32, err: Error) #no_bounds_check {
	cur_n := len(nodes^)
	if intrinsics.expect(u32(cur_n) >= max_nodes, false) {
		return 0, limit_err(.Nodes, "scan tree nodes")
	}
	if docbuf.push(nodes, tok) != nil {
		return 0, ierr(.Out_Of_Memory, "scan tree nodes")
	}
	return u32(cur_n), {}
}

@(private)
emit_tok :: #force_inline proc(c: ^Tree_Copy_Ctx, out_nodes: ^[dynamic]tape.Node, tok: tape.Node, dict_id: int, max_nodes: u32, $BORROW: bool) -> (idx: u32, err: Error) {
	final_tok := tok
	when !BORROW {
		merr: Error
		final_tok, merr = materialize_tok(c, tok, dict_id)
		if merr.kind != .None { return 0, merr }
	} else {
		_ = c; _ = dict_id
	}
	return emit_tree_node(out_nodes, final_tok, max_nodes)
}

@(private)
emit_fail_paths :: proc(
	answers: ^Tree_Ans_Buf,
	demand: ^tape.Demand,
	to: u32,
	outcome: tape.Presence,
	depth: u64,
	at, owner: tape.Node_Index,
) -> Error {
	last := demand.nodes[to].last
	fallback := owner if owner != tape.NO_NODE else at
	for m in to ..= last {
		dn := demand.nodes[m]
		for p in demand.ends[dn.ends:][:dn.n_ends] {
			miss := outcome == .Missing && depth >= u64(demand.paths[p].alls_end)
			who := fallback if miss else at
			res := outcome if outcome != .Missing || miss else .Wrong_Kind
			if aerr := ans_push(answers, Tree_Ans{node = who, path = p, outcome = res}); aerr.kind != .None {
				return aerr
			}
		}
	}
	return {}
}

@(private)
emit_end_paths :: #force_inline proc(answers: ^Tree_Ans_Buf, demand: ^tape.Demand, to: u32, node: tape.Node_Index) -> Error {
	dn := &demand.nodes[to]
	for p in demand.ends[dn.ends:][:dn.n_ends] {
		if aerr := ans_push(answers, Tree_Ans{node = node, path = p, outcome = .Found}); aerr.kind != .None {
			return aerr
		}
	}
	return {}
}

@(private)
emit_oob_array_misses :: proc(answers: ^Tree_Ans_Buf, demand: ^tape.Demand, dnode, out_node, orig_count: u32, depth: u64) -> Error {
	dn := &demand.nodes[dnode]
	for &e in demand.edges[dn.edges:][:dn.n_edges] {
		if idx, ok := e.step.(tape.Index); ok && u64(i64(idx)) >= u64(orig_count) {
			if ferr := emit_fail_paths(answers, demand, e.to, .Missing, depth, tape.Node_Index(out_node), tape.Node_Index(out_node)); ferr.kind != .None {
				return ferr
			}
		}
	}
	return {}
}

@(private)
record_obj_missing :: proc(
	dnode: u32,
	out_node: u32,
	seen_lo: u64,
	seen_heap_off: u32,
	seen_bits: []bool,
	demand: ^tape.Demand,
	depth: u64,
	answers: ^Tree_Ans_Buf,
	missing: ^[dynamic]Tree_Miss,
	miss_names: ^[dynamic]u8,
) -> Error {
	dn := &demand.nodes[dnode]
	for i in 0 ..< int(dn.n_edges) {
		if frame_edge_seen(seen_lo, seen_heap_off, seen_bits, i) { continue }
		e := demand.edges[dn.edges + u32(i)]
		name, is_name := e.step.(tape.Name)
		if !is_name { continue }
		ns := string(name)
		lo := u32(len(miss_names^))
		if len(ns) > 0 && !append_slice(miss_names, transmute([]u8)ns) {
			return ierr(.Out_Of_Memory, "scan missing name")
		}
		if _, aerr := append(missing, Tree_Miss{node = tape.Node_Index(out_node), lo = lo, n = u32(len(ns))}); aerr != nil {
			return ierr(.Out_Of_Memory, "scan missing")
		}
		if ferr := emit_fail_paths(answers, demand, e.to, .Missing, depth, tape.Node_Index(out_node), tape.Node_Index(out_node)); ferr.kind != .None {
			return ferr
		}
	}
	return {}
}

@(private)
guide_array_is_partial :: proc "contextless" (dn: ^tape.Demand_Node, demand: ^tape.Demand, orig_count: u32) -> (partial: bool, stop_idx: u32) {
	if .Alls in dn.flags {
		return false, orig_count
	}
	if orig_count == 0 {
		return false, 0
	}
	stop_idx = 0
	covered := false
	for &e in demand.edges[dn.edges:][:dn.n_edges] {
		#partial switch s in e.step {
		case tape.Index:
			idx := u64(i64(s))
			if idx < u64(orig_count) && u32(idx + 1) > stop_idx {
				stop_idx = u32(idx + 1)
			}
		case tape.Slice:
			lo, hi := tape.slice_bounds(s, i64(orig_count))
			if lo < hi && u32(hi) > stop_idx {
				stop_idx = u32(hi)
			}
			if lo == 0 && hi >= i64(orig_count) {
				covered = true
			}
		}
	}
	return !covered, stop_idx
}

@(private)
frame_edge_seen :: #force_inline proc "contextless" (seen_lo: u64, seen_heap_off: u32, seen_bits: []bool, rel_i: int) -> bool #no_bounds_check {
	if seen_heap_off == 0 {
		return (seen_lo & (u64(1) << uint(rel_i))) != 0
	}
	return seen_bits[int(seen_heap_off - 1) + rel_i]
}

@(private)
frame_edge_mark :: #force_inline proc "contextless" (seen_lo: ^u64, seen_heap_off: u32, seen_bits: []bool, rel_i: int) #no_bounds_check {
	if seen_heap_off == 0 {
		seen_lo^ |= u64(1) << uint(rel_i)
	} else {
		seen_bits[int(seen_heap_off - 1) + rel_i] = true
	}
}

@(private)
match_non_dict_key :: proc "contextless" (
	file_data: []u8,
	st: Tree_Streams,
	copy_ctx: ^Tree_Copy_Ctx,
	dn: ^tape.Demand_Node,
	edges: []tape.Demand_Edge,
	key_tok: tape.Node,
	key_dict_id: int,
	$BORROW: bool,
) -> int #no_bounds_check {
	if dn.names == 0 {
		return -1
	}
	ksrc: []u8
	when BORROW {
		ksrc = file_data
		_ = st; _ = copy_ctx; _ = key_dict_id
	} else {
		_ = file_data
		if key_dict_id >= 0 {
			ksrc = copy_ctx.dict_bytes
		} else if key_tok.kind == .Bytes {
			ksrc = st.bytes_raw
		} else if key_tok.kind == .Number && key_tok.spelling & tape.NUMBER_KIND != NUM_TEXT {
			ksrc = st.nums_raw
		} else {
			ksrc = st.strings_raw
		}
	}
	buf: [48]u8 = ---
	if kstr, ok := key_text_of(ksrc, key_tok, &buf); ok {
		if !tape.name_maybe(kstr, dn.lengths, dn.heads, dn.tails) {
			return -1
		}
		for i in 0 ..< len(edges) {
			if nm, is_n := edges[i].step.(tape.Name); is_n && string(nm) == kstr {
				return i
			}
		}
		return -1
	}
	// Fallback for keys exceeding `key_text_of`'s 48 B buffer (e.g. long `.Bytes` keys).
	for i in 0 ..< len(edges) {
		if nm, is_n := edges[i].step.(tape.Name); is_n && tape.key_names(&SPEC_FORMATS[.Bstury], ksrc, key_tok, string(nm)) {
			return i
		}
	}
	return -1
}

@(private)
open_container_checked :: #force_inline proc "contextless" (
	op: u8,
	tree: []u8,
	node_count, count_overflow: u32,
	pos: ^int,
	ni, ci: ^u32,
) -> (is_obj: bool, cc: u32, err: Error) #no_bounds_check {
	if op <= OP_ARR_INLINE_HI {
		cc = u32(op - OP_ARR_INLINE_LO)
	} else if op == OP_ARR_VAR {
		v, ok := read_uvarint(tree, pos)
		if !ok || v > u64(node_count) { return false, 0, ierr(.Bad_Stream, "arr count", u64(pos^)) }
		cc = u32(v)
	} else if op >= OP_OBJ_INLINE_LO && op <= OP_OBJ_INLINE_HI {
		is_obj = true
		cc = u32(op - OP_OBJ_INLINE_LO)
	} else if op == OP_OBJ_VAR {
		is_obj = true
		v, ok := read_uvarint(tree, pos)
		if !ok || v > u64(node_count) { return true, 0, ierr(.Bad_Stream, "obj count", u64(pos^)) }
		cc = u32(v)
	} else {
		return false, 0, ierr(.Bad_Data, "unknown opcode", u64(pos^ - 1))
	}
	min_child_nodes := u64(cc) * (2 if is_obj else 1)
	if min_child_nodes > u64(node_count - ni^ - 1) {
		return false, 0, ierr(.Bad_Stream, "container child count exceeds nodes", u64(pos^))
	}
	if cc >= u32(tape.MAX_CHILDREN) {
		if ci^ >= count_overflow {
			return false, 0, ierr(.Bad_Stream, "count_overflow mismatch", u64(pos^))
		}
		ci^ += 1
	}
	ni^ += 1
	return is_obj, cc, {}
}

@(private)
check_str_utf8 :: #force_inline proc "contextless" (
	strings_raw: []u8,
	lo_rel, l, str_len: u64,
	pos: int,
	$CHECK_UTF8: bool,
	$LAZY_UTF8: bool,
) -> (is_ascii: bool, err: Error) #no_bounds_check {
	when CHECK_UTF8 {
		when LAZY_UTF8 {
			valid: bool
			valid, is_ascii = kernel.utf8_valid(strings_raw[int(lo_rel) : int(lo_rel + l)])
			if !valid {
				return false, ierr(.Bad_Utf8, "lazy str utf8", u64(pos))
			}
		} else {
			if !utf8_boundary_ok(strings_raw, lo_rel + l, str_len) {
				return false, ierr(.Bad_Utf8, "str utf8 boundary", u64(pos))
			}
		}
	} else {
		is_ascii = true
	}
	return is_ascii, {}
}

@(private)
scan_tree_streams :: proc(
	file_data: []u8,
	st: Tree_Streams,
	node_count: u32,
	count_overflow: u32,
	doc_flags: u32,
	doc_dups: tape.Duplicates,
	demand: ^tape.Demand,
	read: tape.Read_Options,
	borrow: bool,
	lim: Load_Limits,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, handled: bool, stopped: bool, used_nodes: u32, used_arena: u64, err: Error) #no_bounds_check {
	if node_count == 0 {
		return {}, false, false, 0, 0, ierr(.Bad_Stream, "zero node_count")
	}
	if u64(node_count) > u64(len(st.tree_raw)) {
		return {}, false, false, 0, 0, ierr(.Bad_Stream, "node_count exceeds tree bytes")
	}
	if count_overflow > node_count {
		return {}, false, false, 0, 0, ierr(.Bad_Stream, "count_overflow exceeds node_count")
	}

	allow_dates := doc_flags & DOC_FLAG_DATES != 0
	allow_tmpls := doc_flags & DOC_FLAG_TEMPLATES != 0
	can_stop := read.stop_early && demand_can_stop_early(demand, doc_dups)

	// 1. Decode `STREAM_DICT` via shared `decode_tree_dict` (inline for `dcount <= 64`).
	dict_inline: [64]tape.Node = ---
	dict_copied_inline: [64]u64 = ---
	dict_copied: []u64
	dict_copied_heap := false
	dict_src_cur := u64(0)
	dict_nodes, dict_bytes, dict_count_val, dict_nodes_heap, dict_err := decode_tree_dict(
		st.dict_raw, st.dict_off, nil, &dict_src_cur, true, lim, dict_inline[:], allocator, false,
	)
	if dict_err.kind != .None {
		return {}, false, false, 0, 0, dict_err
	}
	defer {
		if dict_nodes_heap && len(dict_nodes) > 0 { delete(dict_nodes, allocator) }
		if dict_copied_heap && len(dict_copied) > 0 { delete(dict_copied, allocator) }
	}
	if !borrow && dict_count_val > 0 {
		if dict_count_val <= 64 {
			dict_copied = dict_copied_inline[:int(dict_count_val)]
			runtime.mem_zero(raw_data(dict_copied), int(dict_count_val) * size_of(u64))
		} else {
			dc, dcerr := make([]u64, int(dict_count_val), allocator)
			if dcerr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "dict copied") }
			dict_copied = dc
			dict_copied_heap = true
		}
	}

	// 2. Pre-classify `Demand_Node`s and pre-match `STREAM_DICT` keys (with `i16` overflow guards).
	n_dnodes := len(demand.nodes)
	gi_inline: [64]Guide_Info = ---
	guide_infos: []Guide_Info
	gi_heap := false
	defer if gi_heap { delete(guide_infos, allocator) }
	if n_dnodes <= 64 {
		guide_infos = gi_inline[:n_dnodes]
	} else {
		g, gerr := make([]Guide_Info, n_dnodes, allocator)
		if gerr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "guide infos") }
		guide_infos = g
		gi_heap = true
	}

	name_dnodes := 0
	for i in 0 ..< n_dnodes {
		dn := &demand.nodes[i]
		gi := Guide_Info {
			name_count = u32(dn.names),
			dict_slot  = -1,
			total_ends = u16(min(int(dn.n_ends), int(max(u16)))),
		}
		if .Alls in dn.flags {
			for &e in demand.edges[dn.edges:][:dn.n_edges] {
				if _, is_all := e.step.(tape.All); is_all {
					gi.has_all = true
					gi.all_to = e.to
					gi.all_is_end = demand.nodes[e.to].n_ends > 0
					gi.simple_all = dn.n_edges == 1
					break
				}
			}
		}
		if dn.names > 0 && dn.n_edges <= u32(max(i16)) {
			name_dnodes += 1
		}
		guide_infos[i] = gi
	}

	has_flat_leaf := false
	de_inline: [256]i16 = ---
	dict_edge: []i16
	de_heap := false
	defer if de_heap { delete(dict_edge, allocator) }
	if dict_count_val > 0 && name_dnodes > 0 && name_dnodes <= int(max(i16)) && u64(name_dnodes) * u64(dict_count_val) <= 65536 {
		total_de := name_dnodes * int(dict_count_val)
		if total_de <= 256 {
			dict_edge = de_inline[:total_de]
		} else {
			de, deerr := make([]i16, total_de, allocator)
			if deerr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "dict edge") }
			dict_edge = de
			de_heap = true
		}
		for i in 0 ..< total_de { dict_edge[i] = -1 }

		slot := 0
		for i in 0 ..< n_dnodes {
			dn := &demand.nodes[i]
			if dn.names == 0 || dn.n_edges > u32(max(i16)) { continue }
			guide_infos[i].dict_slot = i16(slot)
			row := dict_edge[slot * int(dict_count_val) :][:int(dict_count_val)]
			boff := 0
			for id in 0 ..< int(dict_count_val) {
				dlen := int(dict_nodes[id].n)
				ks := string(dict_bytes[boff : boff + dlen])
				boff += dlen
				if tape.name_maybe(ks, dn.lengths, dn.heads, dn.tails) {
					for ei in 0 ..< int(dn.n_edges) {
						e := demand.edges[dn.edges + u32(ei)]
						if nm, is_n := e.step.(tape.Name); is_n && string(nm) == ks {
							row[id] = i16(ei)
							break
						}
					}
				}
			}
			slot += 1
		}

		for i in 0 ..< n_dnodes {
			dn := &demand.nodes[i]
			gi := &guide_infos[i]
			if dn.names > 0 && dn.names == dn.n_edges && dn.n_edges <= 64 && !gi.has_all && gi.dict_slot >= 0 {
				all_ends := true
				sum_ends := u32(0)
				for &e in demand.edges[dn.edges:][:dn.n_edges] {
					ne := demand.nodes[e.to].n_ends
					if ne == 0 {
						all_ends = false
						break
					}
					sum_ends += ne
				}
				if all_ends && sum_ends <= u32(max(u16)) {
					gi.flat_obj_leaf = true
					gi.total_ends = u16(sum_ends)
					has_flat_leaf = true
				}
			}
		}
	}

	// 3. Validate `STREAM_STRINGS` upfront ONLY when `!can_stop`.
	str_all_ascii := true
	if !can_stop && len(st.strings_raw) > 0 {
		valid, is_ascii := kernel.utf8_valid(st.strings_raw)
		if !valid { return {}, false, false, 0, 0, ierr(.Bad_Utf8, "strings invalid utf8") }
		str_all_ascii = is_ascii
	}

	copy_ctx := Tree_Copy_Ctx {
		dict_bytes  = dict_bytes,
		dict_src    = dict_nodes,
		dict_copied = dict_copied,
		strings_raw = st.strings_raw,
		bytes_raw   = st.bytes_raw,
		nums_raw    = st.nums_raw,
		max_arena   = lim.max_arena_bytes,
	}
	copy_ctx.owned_src.allocator = allocator
	defer if (err.kind != .None || !handled) && cap(copy_ctx.owned_src) > 0 {
		delete(copy_ctx.owned_src)
	}

	out_nodes: [dynamic]tape.Node
	out_counts: [dynamic]tape.Child_Count
	answers: Tree_Ans_Buf = ---
	answers.inline_len = 0
	answers.heap = {}
	kept: [dynamic]Tree_Kept
	missing: [dynamic]Tree_Miss
	miss_names: [dynamic]u8
	seen_bits: [dynamic]bool
	out_nodes.allocator = allocator
	out_counts.allocator = allocator
	answers.heap.allocator = allocator
	kept.allocator = allocator
	missing.allocator = allocator
	miss_names.allocator = allocator
	seen_bits.allocator = allocator
	defer {
		if cap(out_counts) > 0    { delete(out_counts) }
		if cap(answers.heap) > 0  { delete(answers.heap) }
		if cap(kept) > 0          { delete(kept) }
		if cap(missing) > 0       { delete(missing) }
		if cap(miss_names) > 0    { delete(miss_names) }
		if cap(seen_bits) > 0     { delete(seen_bits) }
		if (err.kind != .None || !handled) && cap(out_nodes) > 0 {
			delete(out_nodes)
		}
	}

	n_paths := len(demand.paths)
	raw_hint := min(int(node_count), 16) if (can_stop || (has_flat_leaf && node_count > 2048)) else (min(int(node_count), 256) if node_count <= 2048 else min(int(node_count) / 4, 4096))
	nodes_hint := min(raw_hint, int(lim.max_nodes))
	if nodes_hint > 0 {
		if rerr := non_zero_reserve(&out_nodes, nodes_hint); rerr != nil {
			return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "scan tree nodes reserve")
		}
	}

	// 4. Dispatch specialized walk variants (`BORROW`, `CHECK_UTF8`, `LAZY_UTF8`).
	if borrow {
		if can_stop {
			handled, stopped, err = scan_tree_walk(file_data, st, node_count, count_overflow, allow_dates, allow_tmpls, doc_dups, demand, guide_infos, dict_edge, dict_nodes, dict_count_val, &copy_ctx, &out_nodes, &out_counts, &answers, &kept, &missing, &miss_names, &seen_bits, true, lim, allocator, true, true, true)
		} else if str_all_ascii {
			handled, stopped, err = scan_tree_walk(file_data, st, node_count, count_overflow, allow_dates, allow_tmpls, doc_dups, demand, guide_infos, dict_edge, dict_nodes, dict_count_val, &copy_ctx, &out_nodes, &out_counts, &answers, &kept, &missing, &miss_names, &seen_bits, false, lim, allocator, true, false, false)
		} else {
			handled, stopped, err = scan_tree_walk(file_data, st, node_count, count_overflow, allow_dates, allow_tmpls, doc_dups, demand, guide_infos, dict_edge, dict_nodes, dict_count_val, &copy_ctx, &out_nodes, &out_counts, &answers, &kept, &missing, &miss_names, &seen_bits, false, lim, allocator, true, true, false)
		}
	} else {
		if can_stop {
			handled, stopped, err = scan_tree_walk(file_data, st, node_count, count_overflow, allow_dates, allow_tmpls, doc_dups, demand, guide_infos, dict_edge, dict_nodes, dict_count_val, &copy_ctx, &out_nodes, &out_counts, &answers, &kept, &missing, &miss_names, &seen_bits, true, lim, allocator, false, true, true)
		} else if str_all_ascii {
			handled, stopped, err = scan_tree_walk(file_data, st, node_count, count_overflow, allow_dates, allow_tmpls, doc_dups, demand, guide_infos, dict_edge, dict_nodes, dict_count_val, &copy_ctx, &out_nodes, &out_counts, &answers, &kept, &missing, &miss_names, &seen_bits, false, lim, allocator, false, false, false)
		} else {
			handled, stopped, err = scan_tree_walk(file_data, st, node_count, count_overflow, allow_dates, allow_tmpls, doc_dups, demand, guide_infos, dict_edge, dict_nodes, dict_count_val, &copy_ctx, &out_nodes, &out_counts, &answers, &kept, &missing, &miss_names, &seen_bits, false, lim, allocator, false, true, false)
		}
	}
	if err.kind != .None || !handled {
		return {}, handled, false, 0, 0, err
	}

	// 5. Build `partial` (budget-checked, single-pass fast path for `n_paths == 1`).
	if len(missing) > 1 {
		docbuf.sort_by_node(missing[:], true)
	}
	ans_s := ans_slice(&answers)
	// Exact element sizes matching `tape.Partial` (Answer=8 B, Kept_Child=8 B, Missing_Name=12 B).
	partial_est := u64(len(ans_s)) * 8 + u64(len(kept)) * 8 + u64(len(missing)) * 12 + u64(len(miss_names))
	if partial_est > lim.max_arena_bytes {
		return {}, false, false, 0, 0, limit_err(.Memory, "scan tree partial budget")
	}

	partial, part_err := tape.partial_block(n_paths, len(ans_s), len(kept), len(missing), len(miss_names), doc_dups, allocator)
	if part_err != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "scan tree partial") }
	partial.facts = demand.facts

	if n_paths == 1 {
		partial.starts[0] = 0
		partial.starts[1] = u32(len(ans_s))
		dst := raw_data(partial.answers)
		for a, i in ans_s {
			dst[i] = {node = a.node, outcome = a.outcome}
		}
	} else {
		pc_inline: [32]u32 = ---
		pcounts: []u32
		pc_heap := false
		defer if pc_heap { delete(pcounts, allocator) }
		if n_paths <= 32 {
			pcounts = pc_inline[:n_paths]
			runtime.mem_zero(raw_data(pcounts), n_paths * size_of(u32))
		} else {
			pc, pcerr := make([]u32, n_paths, allocator)
			if pcerr != nil {
				free(partial, allocator)
				return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "scan tree path counts")
			}
			pcounts = pc
			pc_heap = true
		}
		for a in ans_s {
			pcounts[a.path] += 1
		}
		for i in 0 ..< n_paths {
			partial.starts[i + 1] = partial.starts[i] + pcounts[i]
		}
		copy(pcounts, partial.starts[:n_paths])
		for a in ans_s {
			idx := pcounts[a.path]
			partial.answers[idx] = {node = a.node, outcome = a.outcome}
			pcounts[a.path] = idx + 1
		}
	}
	for k, i in kept { partial.kept[i] = {node = k.node, index = k.index} }
	for m, i in missing { partial.missing[i] = {node = m.node, lo = m.lo, n = m.n} }
	if len(miss_names) > 0 { copy(partial.names, miss_names[:]) }

	// 6. Zero-copy adoption of `out_nodes`, `out_counts`, and `copy_ctx.owned_src`.
	final_nodes := docbuf.take_slice(&out_nodes)
	final_counts := docbuf.take_slice(&out_counts)
	doc_src: []u8
	owns_src := false
	used_a := u64(0)
	if borrow {
		doc_src = file_data
	} else if len(copy_ctx.owned_src) > 0 {
		doc_src = docbuf.take_slice(&copy_ctx.owned_src)
		owns_src = true
		used_a = u64(len(doc_src))
	}

	tflags := tape_flags_from_doc(doc_flags)
	if owns_src { tflags += {.Owns_Src} }
	if stopped  { tflags += {.Stopped} }
	present := tape.Facts{}
	if doc_flags & DOC_FLAG_DATES != 0     { present += {.Tag} }
	if doc_flags & DOC_FLAG_TEMPLATES != 0 { present += {.Template_Syntax} }
	doc_fmt := format_for(doc_dups, doc_flags & DOC_FLAG_FOLD_CSS != 0, doc_flags & DOC_FLAG_EXT_TAGS != 0, doc_flags & DOC_FLAG_PLAIN_EXPRS != 0)
	doc = tape.Document {
		src        = doc_src,
		nodes      = final_nodes,
		counts     = final_counts,
		present    = present,
		flags      = tflags,
		format     = doc_fmt,
		partial    = partial,
		root_close = u64(len(doc_src)),
		allocator  = allocator,
	}
	return doc, true, stopped, u32(len(final_nodes)), used_a, {}
}
