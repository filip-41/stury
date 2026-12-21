package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/ops/typed"

// Struct prep for direct TOML marshaling: inline-before-section field ordering and path-specific header tables.

// Inline-or-dynamic slice growth helper for stack-first TOML prep buffers.
@(private = "file", require_results)
inline_buf_grow :: proc(inline_buf: []$T, dyn: ^[dynamic]T, cur_len, need: int) -> ([]T, runtime.Allocator_Error) #no_bounds_check {
	using_dyn := cap(dyn^) > 0
	if !using_dyn && need <= len(inline_buf) {
		return inline_buf, nil
	}
	if dyn.allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	when size_of(T) > 0 {
		if need > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	if !using_dyn || len(dyn^) < need {
		base := len(dyn^) if using_dyn else len(inline_buf)
		hi := max(need, base)
		max_elems := max(int) / size_of(T) when size_of(T) > 0 else max(int)
		target := hi * 2 if hi <= max_elems / 2 else max(need, base)
		if err := non_zero_resize(dyn, target); err != nil || len(dyn^) < target || raw_data(dyn^) == nil {
			return nil, err if err != nil else .Out_Of_Memory
		}
		if !using_dyn && cur_len > 0 {
			intrinsics.mem_copy_non_overlapping(raw_data(dyn^), raw_data(inline_buf), cur_len * size_of(T))
		}
	}
	return dyn[:], nil
}

@(private)
Field_Class :: enum u8 {
	Inline,
	Sub_Struct,
	Aot,
}

// Per-occurrence struct descriptor in the type tree (path-specific headers for shared struct types).
@(private)
Toml_Node :: struct {
	inline_count: u32,
	sec_lo:       u32,
}

// One section (`[path]`) or array-of-tables (`[[path]]`) child of a `Toml_Node`.
@(private)
Toml_Sec :: struct {
	hdr_off:    u32,
	hdr_len:    u32,
	child_node: u32,
	is_aot:     bool,
}

// One distinct struct `typeid` recorded while tracing `T` in `plan.records` order.
@(private)
Trace_Struct :: struct {
	plan_st:    typed.Plan_Struct,
	sidx_lo:    u32,
	scount:     u32,
	inline_cnt: u32,
}

@(private)
TOML_INLINE_META :: 128
@(private)
TOML_INLINE_NODES :: 32
@(private)
TOML_INLINE_HDR :: 512

@(private)
Toml_Prep :: struct {
	sort_keys:    bool,
	reorder:      bool,
	has_section:  bool,
	ascii:        bool,
	bad_key:      bool,
	inline_base:  []u32,
	inline_u_sid: []u32,
	inline_sidx:  []u32,
	inline_nodes: []Toml_Node,
	inline_secs:  []Toml_Sec,
	inline_uniq:  []Trace_Struct,
	inline_hdr:   []u8,
	order_base:   []u32,
	base_heap:    bool,
	u_by_sid:     []u32,
	u_sid_heap:   bool,
	sidx_slice:   []u32,
	sidx_len:     int,
	sidx_dyn:     [dynamic]u32,
	nodes_slice:  []Toml_Node,
	nodes_len:    int,
	nodes_dyn:    [dynamic]Toml_Node,
	secs_slice:   []Toml_Sec,
	secs_len:     int,
	secs_dyn:     [dynamic]Toml_Sec,
	uniq_slice:   []Trace_Struct,
	uniq_len:     int,
	uniq_dyn:     [dynamic]Trace_Struct,
	hdr_slice:    []u8,
	hdr_len:      int,
	hdr_dyn:      [dynamic]u8,
	root_u:       u32,
	allocator:    runtime.Allocator,
}

@(private, require_results)
toml_prep_init :: proc(ft: ^Fast_Toml, prep: ^Toml_Prep, plan: ^Plan, allocator: runtime.Allocator) -> ([^]u32, [^]u32, runtime.Allocator_Error) #no_bounds_check {
	if !prep.sort_keys && !prep.reorder && !prep.has_section {
		ft.inline_count[1] = max(u32)
		return nil, nil, nil
	}
	prep.allocator = allocator
	prep.sidx_dyn.allocator = allocator
	prep.nodes_dyn.allocator = allocator
	prep.secs_dyn.allocator = allocator
	prep.uniq_dyn.allocator = allocator
	prep.hdr_dyn.allocator = allocator

	n_meta := typed.plan_meta_count(plan)
	if n_meta > len(prep.inline_base) {
		if allocator.procedure == nil {
			return nil, nil, .Out_Of_Memory
		}
		mem, err := make([]u32, n_meta, allocator)
		if err != nil || len(mem) < n_meta || raw_data(mem) == nil {
			return nil, nil, err if err != nil else .Out_Of_Memory
		}
		umem, uerr := make([]u32, n_meta, allocator)
		if uerr != nil || len(umem) < n_meta || raw_data(umem) == nil {
			delete(mem, allocator)
			return nil, nil, uerr if uerr != nil else .Out_Of_Memory
		}
		prep.order_base, prep.base_heap = mem, true
		prep.u_by_sid, prep.u_sid_heap = umem, true
	} else {
		prep.order_base = prep.inline_base[:n_meta]
		prep.u_by_sid = prep.inline_u_sid[:n_meta]
	}
	for i in 0 ..< n_meta {
		prep.order_base[i] = max(u32)
		prep.u_by_sid[i] = 0
	}

	if err := typed.plan_for_each_struct(plan, prep, toml_prep_struct); err != nil {
		return nil, nil, err
	}

	path_tmp: [dynamic]u8
	path_tmp.allocator = allocator
	defer delete(path_tmp)
	if _, err := toml_build_node(prep, plan, prep.root_u, &path_tmp); err != nil {
		return nil, nil, err
	}
	// Append 16-byte pad to `hdr_slice` so `typed.put_fast_bytes` can safely load 16 bytes from any header.
	pad_end := prep.hdr_len + 16
	perr: runtime.Allocator_Error
	if prep.hdr_slice, perr = inline_buf_grow(prep.inline_hdr, &prep.hdr_dyn, prep.hdr_len, pad_end); perr != nil {
		return nil, nil, perr
	}
	for i in prep.hdr_len ..< pad_end {
		prep.hdr_slice[i] = 0
	}

	ft.nodes = raw_data(prep.nodes_slice)
	ft.secs = raw_data(prep.secs_slice)
	ft.hdr_base = raw_data(prep.hdr_slice)
	ft.node_stack[1] = 0
	ft.inline_count[1] = prep.nodes_slice[0].inline_count
	return raw_data(prep.order_base), raw_data(prep.sidx_slice), nil
}

@(private = "file", require_results)
toml_prep_struct :: proc(prep: ^Toml_Prep, plan: ^Plan, st: typed.Plan_Struct, struct_id: u32, scount: int, ti: ^runtime.Type_Info) -> runtime.Allocator_Error #no_bounds_check {
	if prep.order_base[struct_id] != max(u32) {
		return nil
	}

	lo := prep.sidx_len
	err: runtime.Allocator_Error
	if prep.sidx_slice, err = inline_buf_grow(prep.inline_sidx, &prep.sidx_dyn, lo, lo + scount); err != nil {
		return err
	}
	sub := prep.sidx_slice[lo:lo + scount]
	prep.sidx_len += scount

	// Single O(F) pass: inline fields fill from front, section/AoT fields fill from back (then reverse).
	inline_n := 0
	sec_back := scount
	for fi in 0 ..< scount {
		_, _, is_sec := typed.struct_member_child_struct(plan, st, fi)
		if !is_sec {
			sub[inline_n] = u32(fi)
			inline_n += 1
		} else {
			sec_back -= 1
			sub[sec_back] = u32(fi)
		}
	}
	for a, b := inline_n, scount - 1; a < b; a, b = a + 1, b - 1 {
		sub[a], sub[b] = sub[b], sub[a]
	}
	if prep.sort_keys {
		Member_Sort_Cx :: struct {
			plan: ^Plan,
			st:   typed.Plan_Struct,
		}
		member_less :: proc "contextless" (cx: Member_Sort_Cx, a, b: ^u32) -> bool {
			return typed.struct_member_info(cx.plan, cx.st, int(a^)) < typed.struct_member_info(cx.plan, cx.st, int(b^))
		}
		scx := Member_Sort_Cx{plan = plan, st = st}
		if inline_n > 1 {
			typed.direct_insertion_sort(sub[:inline_n], 0, inline_n - 1, scx, member_less)
		}
		if scount - inline_n > 1 {
			typed.direct_insertion_sort(sub[inline_n:], 0, scount - inline_n - 1, scx, member_less)
		}
	}
	u_idx := u32(prep.uniq_len)
	prep.uniq_slice = inline_buf_grow(prep.inline_uniq, &prep.uniq_dyn, prep.uniq_len, prep.uniq_len + 1) or_return
	prep.uniq_len += 1
	prep.uniq_slice[u_idx] = Trace_Struct{
		plan_st    = st,
		sidx_lo    = u32(lo),
		scount     = u32(scount),
		inline_cnt = u32(inline_n),
	}
	prep.u_by_sid[struct_id] = u_idx
	if ti.id == plan.type {
		prep.root_u = u_idx
	}
	prep.order_base[struct_id] = u32(lo)
	return nil
}

@(private = "file", require_results)
toml_build_node :: proc(prep: ^Toml_Prep, plan: ^Plan, u_idx: u32, path_tmp: ^[dynamic]u8) -> (node_id: u32, err: runtime.Allocator_Error) #no_bounds_check {
	u := prep.uniq_slice[u_idx]
	node_id = u32(prep.nodes_len)
	prep.nodes_slice = inline_buf_grow(prep.inline_nodes, &prep.nodes_dyn, prep.nodes_len, prep.nodes_len + 1) or_return
	prep.nodes_len += 1

	sec_count := int(u.scount - u.inline_cnt)
	sec_lo := u32(prep.secs_len)
	if sec_count > 0 {
		prep.secs_slice = inline_buf_grow(prep.inline_secs, &prep.secs_dyn, prep.secs_len, prep.secs_len + sec_count) or_return
		prep.secs_len += sec_count
	}
	prep.nodes_slice[node_id] = Toml_Node{
		inline_count = u.inline_cnt,
		sec_lo       = sec_lo,
	}

	base_path_len := len(path_tmp^)
	for k in 0 ..< sec_count {
		fi := int(prep.sidx_slice[int(u.sidx_lo) + int(u.inline_cnt) + k])
		name := typed.struct_member_info(plan, u.plan_st, fi)
		child_sid, is_aot, _ := typed.struct_member_child_struct(plan, u.plan_st, fi)

		resize(path_tmp, base_path_len)
		if base_path_len > 0 {
			append(path_tmp, '.') or_return
		}
		bad_utf8, kerr := append_key_segment(path_tmp, name, prep.ascii)
		if kerr != nil {
			return 0, kerr
		}
		if bad_utf8 {
			prep.bad_key = true
			return 0, nil
		}

		brackets := 2 if is_aot else 1
		hlen := 2 + brackets + len(path_tmp^) + brackets
		hoff := prep.hdr_len
		max_hdr := min(u64(max(u32)), u64(max(int))) - 16
		if hlen < 0 || u64(hlen) > max_hdr - u64(hoff) {
			return 0, .Out_Of_Memory
		}
		prep.hdr_slice = inline_buf_grow(prep.inline_hdr, &prep.hdr_dyn, hoff, hoff + hlen) or_return
		prep.hdr_len += hlen
		hp := prep.hdr_slice[hoff:]
		hp[0], hp[1] = '\n', '\n'
		pos := 2
		hp[pos] = '['
		pos += 1
		if is_aot {
			hp[pos] = '['
			pos += 1
		}
		copy(hp[pos:], path_tmp[:])
		pos += len(path_tmp^)
		hp[pos] = ']'
		pos += 1
		if is_aot {
			hp[pos] = ']'
		}

		child_node := toml_build_node(prep, plan, prep.u_by_sid[child_sid], path_tmp) or_return
		prep.secs_slice[int(sec_lo) + k] = Toml_Sec{
			hdr_off    = u32(hoff),
			hdr_len    = u32(hlen),
			child_node = child_node,
			is_aot     = is_aot,
		}
	}
	resize(path_tmp, base_path_len)
	return node_id, nil
}

@(private)
toml_prep_destroy :: proc(prep: ^Toml_Prep) {
	if prep.base_heap {
		delete(prep.order_base, prep.allocator)
	}
	if prep.u_sid_heap {
		delete(prep.u_by_sid, prep.allocator)
	}
	delete(prep.sidx_dyn)
	delete(prep.nodes_dyn)
	delete(prep.secs_dyn)
	delete(prep.uniq_dyn)
	delete(prep.hdr_dyn)
}
