package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Sorting helpers for `marshal_direct`: pre-sorted struct record blocks (`Direct_Sorted_Structs`),
// iterative prefix-word introsort / LSD 8-bit radix sort for string maps, and generic sorted map frames.

// Compact map sort entry (every map entry in a `.Sorted` frame shares `frame.r`).
@(private)
Direct_Sort_Map_Entry :: struct($K: typeid) {
	key: K,
	val: uintptr,
}

@(private)
DIRECT_INLINE_STRUCTS :: 128
@(private)
DIRECT_INLINE_RECS :: 64

// Precomputed per-struct sorted `Record` blocks (`first[struct_id]`). Structs already in sorted order point
// straight at `rec.first` in `plan.records`; only reordered structs copy their records + `.End` into `recs`.
@(private)
Direct_Sorted_Structs :: struct {
	first_inline: []^Record,
	recs_inline:  []Record,
	first:        []^Record,
	first_heap:   bool,
	recs_dyn:     [dynamic]Record,
	allocator:    runtime.Allocator,
}

// Builds per-struct sorted record blocks indexed by `struct_id`.
// When `HAS_STRUCT_PREP` is true, reorders by `struct_sidx[struct_order_base(prep_view, struct_id)..]`;
// otherwise insertion-sorts natively by `plan.meta[rec.meta].name` (`.Text` order).
@(private, require_results)
direct_build_sorted_structs :: #force_no_inline proc(
	$HAS_STRUCT_PREP: bool,
	ss: ^Direct_Sorted_Structs,
	plan: ^Plan,
	prep_view: $PV,
	struct_sidx: [^]u32,
	$struct_order_base: proc "contextless" (pv: PV, struct_id: u32) -> u32,
	allocator: runtime.Allocator,
) -> ([^]^Record, runtime.Allocator_Error) #no_bounds_check {
	when !HAS_STRUCT_PREP {
		_, _ = prep_view, struct_sidx
	}
	if !plan_has_structs(plan) {
		return nil, nil
	}
	ss.allocator = allocator
	ss.recs_dyn.allocator = allocator
	n_meta := len(plan.meta)
	if n_meta > len(ss.first_inline) {
		if allocator.procedure == nil {
			return nil, .Out_Of_Memory
		}
		mem, aerr := make([]^Record, n_meta, allocator)
		if aerr != nil || len(mem) < n_meta || raw_data(mem) == nil {
			return nil, aerr if aerr != nil else .Out_Of_Memory
		}
		ss.first, ss.first_heap = mem, true
	} else {
		ss.first = ss.first_inline[:n_meta]
		if n_meta > 0 {
			intrinsics.mem_zero(raw_data(ss.first), n_meta * size_of(^Record))
		}
	}
	need_recs := 0
	for &rec in plan.records {
		if rec.kind != .Struct && rec.kind != .Required {
			continue
		}
		scount := int(plan.meta[rec.meta].count)
		struct_id := intrinsics.ptr_offset(rec.first, scount).meta
		if ss.first[struct_id] != nil {
			continue
		}
		in_order := true
		when HAS_STRUCT_PREP {
			base := int(struct_order_base(prep_view, struct_id))
			for i in 0 ..< scount {
				if struct_sidx[base + i] != u32(i) {
					in_order = false
					break
				}
			}
		} else {
			block := ([^]Record)(rec.first)
			for i := 1; i < scount; i += 1 {
				if plan.meta[block[i].meta].name < plan.meta[block[i - 1].meta].name {
					in_order = false
					break
				}
			}
		}
		if in_order {
			ss.first[struct_id] = rec.first
		} else {
			ss.first[struct_id] = (^Record)(uintptr(1))
			need_recs += scount + 1
		}
	}
	if need_recs == 0 {
		return raw_data(ss.first), nil
	}
	recs: []Record
	if need_recs <= len(ss.recs_inline) {
		recs = ss.recs_inline[:need_recs]
	} else {
		if allocator.procedure == nil {
			return nil, .Out_Of_Memory
		}
		if aerr := non_zero_resize(&ss.recs_dyn, need_recs); aerr != nil || len(ss.recs_dyn) < need_recs || raw_data(ss.recs_dyn) == nil {
			return nil, aerr if aerr != nil else .Out_Of_Memory
		}
		recs = ss.recs_dyn[:need_recs]
	}
	pos := 0
	for &rec in plan.records {
		if rec.kind != .Struct && rec.kind != .Required {
			continue
		}
		scount := int(plan.meta[rec.meta].count)
		struct_id := intrinsics.ptr_offset(rec.first, scount).meta
		if uintptr(ss.first[struct_id]) != 1 {
			continue
		}
		dst := &recs[pos]
		when HAS_STRUCT_PREP {
			base := int(struct_order_base(prep_view, struct_id))
			for i in 0 ..< scount {
				recs[pos + i] = intrinsics.ptr_offset(rec.first, int(struct_sidx[base + i]))^
			}
			recs[pos + scount] = intrinsics.ptr_offset(rec.first, scount)^
		} else {
			block := ([^]Record)(rec.first)
			sub := recs[pos:pos + scount]
			sub[0] = block[0]
			for i := 1; i < scount; i += 1 {
				cur_rec := block[i]
				cur_name := plan.meta[cur_rec.meta].name
				j := i - 1
				for j >= 0 && cur_name < plan.meta[sub[j].meta].name {
					sub[j + 1] = sub[j]
					j -= 1
				}
				sub[j + 1] = cur_rec
			}
			recs[pos + scount] = block[scount]
		}
		ss.first[struct_id] = dst
		pos += scount + 1
	}
	return raw_data(ss.first), nil
}

@(private)
direct_sorted_structs_destroy :: proc(ss: ^Direct_Sorted_Structs) {
	if ss.first_heap {
		delete(ss.first, ss.allocator)
	}
	delete(ss.recs_dyn)
}

@(private, require_results)
direct_step_sorted :: #force_inline proc(
	frame_r: ^Record, at: uintptr, left, step0: int, aux0: u32, top: int, sorted_entries: ^[dynamic]Direct_Sort_Map_Entry($K), w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sort_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^K) -> ([^]u8, [^]u8, [^]u8, bool),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
) -> (step: int, aux: u32, buf, p, limit: [^]u8, vf: ^Record, va: uintptr, res: Step_Result) #no_bounds_check {
	step, aux = step0, aux0
	buf, p, limit = buf0, p0, limit0
	if step >= left {
		buf, p, limit = close_container(w, buf, p, limit, true, aux, top - 1)
		resize(sorted_entries, int(at))
		return step, aux, buf, p, limit, nil, 0, .Closed
	}
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = grow(w, buf, p, slop, slop)
	}
	e := &sorted_entries[step]
	step += 1
	ok: bool
	buf, p, limit, ok = put_sort_key(w, buf, p, limit, &aux, top, &e.key)
	if !ok {
		return step, aux, buf, p, limit, nil, 0, .Refused
	}
	return step, aux, buf, p, limit, frame_r, e.val, .Value
}

// Compact 16-byte string-map sort item: big-endian 8-byte key prefix plus map slot index.
@(private)
Direct_Str_Sort_Item :: struct {
	word: u64,
	slot: u64,
}
#assert(size_of(Direct_Str_Sort_Item) == 16)

@(private = "file")
DIRECT_STR_RADIX_MIN :: 256

@(private = "file", require_results)
direct_key_word :: #force_inline proc "contextless" (s: string, d: int) -> u64 #no_bounds_check {
	n := len(s)
	if d >= n {
		return 0
	}
	rem := n - d
	p := raw_data(s)[d:]
	if rem >= 8 {
		return u64(intrinsics.unaligned_load((^u64be)(p)))
	}
	word: u64
	if rem >= 4 {
		word = u64(intrinsics.unaligned_load((^u32be)(p))) << 32
		for i := 4; i < rem; i += 1 {
			word |= u64(p[i]) << uint(56 - 8 * i)
		}
		return word
	}
	for i := 0; i < rem; i += 1 {
		word |= u64(p[i]) << uint(56 - 8 * i)
	}
	return word
}

@(private = "file", require_results)
direct_key_word_len_first :: #force_inline proc "contextless" (s: string) -> u64 #no_bounds_check {
	n := len(s)
	if n == 0 {
		return 0
	}
	// Keys of len >= 255 share the `255 << 56` sentinel with zeroed low 56 bits so they always
	// compare equal on `word` and fall through to exact `(len(a), a) < (len(b), b)` tie-breaking.
	if n >= 255 {
		return u64(255) << 56
	}
	len_byte := u64(n) << 56
	p := raw_data(s)
	if n >= 8 {
		return len_byte | (u64(intrinsics.unaligned_load((^u64be)(p))) >> 8)
	}
	word := len_byte
	if n >= 4 {
		word |= u64(intrinsics.unaligned_load((^u32be)(p))) << 24
		for i := 4; i < n; i += 1 {
			word |= u64(p[i]) << uint(48 - 8 * i)
		}
		return word
	}
	for i := 0; i < n; i += 1 {
		word |= u64(p[i]) << uint(48 - 8 * i)
	}
	return word
}

@(private = "file", require_results)
direct_str_tail_less :: #force_inline proc "contextless" (a, b: string, start: int) -> bool #no_bounds_check {
	na, nb := len(a), len(b)
	m := min(na, nb)
	if m <= start {
		return na < nb
	}
	pa, pb := raw_data(a), raw_data(b)
	i := start
	for i + 8 <= m {
		wa := u64(intrinsics.unaligned_load((^u64be)(pa[i:])))
		wb := u64(intrinsics.unaligned_load((^u64be)(pb[i:])))
		if wa != wb {
			return wa < wb
		}
		i += 8
	}
	for ; i < m; i += 1 {
		if pa[i] != pb[i] {
			return pa[i] < pb[i]
		}
	}
	return na < nb
}

@(private = "file")
Direct_Str_Sort_Ctx :: struct {
	keys:     [^]string,
	next_off: int,
}

@(private = "file", require_results)
direct_str_item_less :: #force_inline proc "contextless" (ctx: Direct_Str_Sort_Ctx, a, b: ^Direct_Str_Sort_Item) -> bool #no_bounds_check {
	if a.word != b.word {
		return a.word < b.word
	}
	return direct_str_tail_less(ctx.keys[a.slot], ctx.keys[b.slot], ctx.next_off)
}

@(private = "file", require_results)
direct_str_item_less_len_first :: #force_inline proc "contextless" (ctx: Direct_Str_Sort_Ctx, a, b: ^Direct_Str_Sort_Item) -> bool #no_bounds_check {
	if a.word != b.word {
		return a.word < b.word
	}
	sa, sb := ctx.keys[a.slot], ctx.keys[b.slot]
	na, nb := len(sa), len(sb)
	if na != nb {
		return na < nb
	}
	return direct_str_tail_less(sa, sb, 0 if na >= 255 else ctx.next_off)
}

@(private = "file")
direct_sort_str_items_intro :: #force_inline proc "contextless" (s: []Direct_Str_Sort_Item, keys: [^]string, next_off: int) #no_bounds_check {
	direct_introsort(s, Direct_Str_Sort_Ctx{keys, next_off}, direct_str_item_less)
}

@(private = "file")
direct_sort_str_items_intro_len_first :: #force_inline proc "contextless" (s: []Direct_Str_Sort_Item, keys: [^]string, next_off: int) #no_bounds_check {
	direct_introsort(s, Direct_Str_Sort_Ctx{keys, next_off}, direct_str_item_less_len_first)
}

// Single LSD 8-bit radix pass over `seg[i].word`, skipping bytes that do not vary across `seg`.
@(private = "file")
direct_radix_words :: proc "contextless" (seg, tmp: []Direct_Str_Sort_Item) #no_bounds_check {
	m := len(seg)
	all_or, all_and := u64(0), ~u64(0)
	for it in seg {
		all_or |= it.word
		all_and &= it.word
	}
	varying := all_or ~ all_and
	src, dst := seg, tmp
	for b in uint(0) ..< 8 {
		shift := 8 * b
		if (varying >> shift) & 0xFF == 0 {
			continue
		}
		counts: [256]int
		for it in src {
			counts[(it.word >> shift) & 0xFF] += 1
		}
		sum := 0
		for &c in counts {
			c, sum = sum, sum + c
		}
		for it in src {
			k := (it.word >> shift) & 0xFF
			dst[counts[k]] = it
			counts[k] += 1
		}
		src, dst = dst, src
	}
	if raw_data(src) != raw_data(seg) {
		intrinsics.mem_copy_non_overlapping(raw_data(seg), raw_data(src), m * size_of(Direct_Str_Sort_Item))
	}
}

// Sorts string-map items lexicographically (`!LEN_FIRST`) or by `(len(s), lex)` (`LEN_FIRST`, canonical CBOR order):
// iterative prefix-word introsort for small maps, iterative LSD 8-bit radix sort skipping invariant prefix bytes for
// large maps (`>= DIRECT_STR_RADIX_MIN`), falling back to in-place introsort if scratch allocation fails.
@(private = "file")
direct_sort_str_items :: proc($LEN_FIRST: bool, items: []Direct_Str_Sort_Item, keys: [^]string, allocator: runtime.Allocator) #no_bounds_check {
	n := len(items)
	if n < DIRECT_STR_RADIX_MIN || allocator.procedure == nil {
		when LEN_FIRST {
			direct_sort_str_items_intro_len_first(items, keys, 7)
		} else {
			direct_sort_str_items_intro(items, keys, 8)
		}
		return
	}
	tmp, aerr := make([]Direct_Str_Sort_Item, n, allocator)
	if aerr != nil || len(tmp) < n || raw_data(tmp) == nil {
		when LEN_FIRST {
			direct_sort_str_items_intro_len_first(items, keys, 7)
		} else {
			direct_sort_str_items_intro(items, keys, 8)
		}
		return
	}
	defer delete(tmp, allocator)

	// Iterative work stack of `(lo, hi, depth_bytes)` ranges to radix-sort.
	work: [64]Direct_Sort_Range = ---
	wp := 1
	work[0] = {lo = 0, hi = n, depth = 0}
	for wp > 0 {
		wp -= 1
		rng := work[wp]
		seg := items[rng.lo:rng.hi]
		m := len(seg)
		direct_radix_words(seg, tmp[rng.lo:rng.hi])
		when LEN_FIRST {
			if rng.depth == 0 {
				for lo := 0; lo < m; {
					hi := lo + 1
					w0 := seg[lo].word
					for hi < m && seg[hi].word == w0 {
						hi += 1
					}
					run_len := hi - lo
					if run_len > 1 {
						top_len := w0 >> 56
						if top_len >= 255 {
							// All keys in this run have len >= 255; pack exact length into `word` so introsort
							// orders by exact length first, then compares from byte 0 on equal lengths.
							for &it in seg[lo:hi] {
								it.word = u64(len(keys[it.slot]))
							}
							direct_sort_str_items_intro(seg[lo:hi], keys, 0)
						} else if top_len > 7 {
							// All keys in this run have identical length `top_len` and identical prefix `[:7]`.
							for &it in seg[lo:hi] {
								it.word = direct_key_word(keys[it.slot], 7)
							}
							if run_len >= DIRECT_STR_RADIX_MIN && wp < len(work) {
								work[wp] = {lo = rng.lo + lo, hi = rng.lo + hi, depth = 7}
								wp += 1
							} else {
								direct_sort_str_items_intro(seg[lo:hi], keys, 15)
							}
						}
					}
					lo = hi
				}
				continue
			}
		}
		next_d := rng.depth + 8
		for lo := 0; lo < m; {
			hi := lo + 1
			w0 := seg[lo].word
			for hi < m && seg[hi].word == w0 {
				hi += 1
			}
			run_len := hi - lo
			if run_len > 1 {
				if w0 & 0xFF == 0 {
					direct_sort_str_items_intro(seg[lo:hi], keys, next_d)
				} else {
					for &it in seg[lo:hi] {
						it.word = direct_key_word(keys[it.slot], next_d)
					}
					if run_len >= DIRECT_STR_RADIX_MIN && wp < len(work) {
						work[wp] = {lo = rng.lo + lo, hi = rng.lo + hi, depth = next_d}
						wp += 1
					} else {
						direct_sort_str_items_intro(seg[lo:hi], keys, next_d + 8)
					}
				}
			}
			lo = hi
		}
	}
}

// Collects occupied string-map slots into `inline_buf` (or a heap slice on overflow) and sorts them
// lexicographically (`!LEN_FIRST`) or by `(len(s), lex)` (`LEN_FIRST`). Caller frees `heap_items` when non-empty.
@(private, require_results)
direct_collect_sorted_str_slots :: #force_inline proc(
	$LEN_FIRST: bool, inline_buf: []Direct_Str_Sort_Item, keys_arr: [^]string, hs: [^]uintptr, mlen, mcap: int, allocator: runtime.Allocator,
) -> (items, heap_items: []Direct_Str_Sort_Item, err: runtime.Allocator_Error) #no_bounds_check {
	if mlen <= len(inline_buf) {
		items = inline_buf[:mlen]
	} else {
		if allocator.procedure == nil {
			return nil, nil, .Out_Of_Memory
		}
		aerr: runtime.Allocator_Error
		heap_items, aerr = make([]Direct_Str_Sort_Item, mlen, allocator)
		if aerr != nil || len(heap_items) < mlen || raw_data(heap_items) == nil {
			return nil, nil, aerr if aerr != nil else .Out_Of_Memory
		}
		items = heap_items
	}
	count := 0
	for slot in 0 ..< mcap {
		if !runtime.map_hash_is_valid(hs[slot]) {
			continue
		}
		when LEN_FIRST {
			items[count] = {word = direct_key_word_len_first(keys_arr[slot]), slot = u64(slot)}
		} else {
			items[count] = {word = direct_key_word(keys_arr[slot], 0), slot = u64(slot)}
		}
		count += 1
	}
	items = items[:count]
	if count > 1 {
		direct_sort_str_items(LEN_FIRST, items, keys_arr, allocator)
	}
	return items, heap_items, nil
}

@(private = "file")
Direct_Sort_Range :: struct {
	lo:    int,
	hi:    int,
	depth: int,
}

@(private = "file")
direct_insertion_sort :: #force_inline proc "contextless" (s: []$E, lo, hi: int, ctx: $C, $less: proc "contextless" (ctx: C, a, b: ^E) -> bool) #no_bounds_check {
	for i := lo + 1; i <= hi; i += 1 {
		cur := s[i]
		j := i - 1
		for j >= lo && less(ctx, &cur, &s[j]) {
			s[j + 1] = s[j]
			j -= 1
		}
		s[j + 1] = cur
	}
}

@(private = "file", cold)
direct_heapsort :: #force_no_inline proc "contextless" (s: []$E, ctx: $C, $less: proc "contextless" (ctx: C, a, b: ^E) -> bool) #no_bounds_check {
	sift_down :: #force_inline proc "contextless" (arr: []E, start, end: int, c: C, $cmp: proc "contextless" (c: C, a, b: ^E) -> bool) #no_bounds_check {
		root := start
		for {
			child := root * 2 + 1
			if child >= end {
				return
			}
			if child + 1 < end && cmp(c, &arr[child], &arr[child + 1]) {
				child += 1
			}
			if !cmp(c, &arr[root], &arr[child]) {
				return
			}
			arr[root], arr[child] = arr[child], arr[root]
			root = child
		}
	}
	m := len(s)
	for start := m / 2 - 1; start >= 0; start -= 1 {
		sift_down(s, start, m, ctx, less)
	}
	for end := m - 1; end > 0; end -= 1 {
		s[0], s[end] = s[end], s[0]
		sift_down(s, 0, end, ctx, less)
	}
}

// In-place O(n log n) worst-case iterative introsort (median-of-3 Hoare partition, insertion sort for <= 16,
// heapsort fallback when depth exceeds 2 * log2(n)). Zero allocation, zero recursion (`freestanding_wasm32` safe).
@(private = "file")
direct_introsort :: proc "contextless" (s: []$E, ctx: $C, $less: proc "contextless" (ctx: C, a, b: ^E) -> bool) #no_bounds_check {
	n := len(s)
	if n <= 1 {
		return
	}
	if n <= 16 {
		direct_insertion_sort(s, 0, n - 1, ctx, less)
		return
	}
	// Always pushing the larger half bounds stack depth to <= floor(log2(n)) <= 63.
	stack: [64]Direct_Sort_Range = ---
	sp := 0
	lo, hi := 0, n - 1
	depth := 2 * (63 - int(intrinsics.count_leading_zeros(u64(n))))
	for {
		for hi - lo >= 16 {
			if depth == 0 {
				direct_heapsort(s[lo:hi + 1], ctx, less)
				hi = lo
				break
			}
			depth -= 1
			mid := lo + ((hi - lo) >> 1)
			if less(ctx, &s[mid], &s[lo]) {
				s[lo], s[mid] = s[mid], s[lo]
			}
			if less(ctx, &s[hi], &s[mid]) {
				s[mid], s[hi] = s[hi], s[mid]
				if less(ctx, &s[mid], &s[lo]) {
					s[lo], s[mid] = s[mid], s[lo]
				}
			}
			pivot := s[mid]
			i, j := lo, hi
			for {
				for {
					i += 1
					if !less(ctx, &s[i], &pivot) {
						break
					}
				}
				for {
					j -= 1
					if !less(ctx, &pivot, &s[j]) {
						break
					}
				}
				if i >= j {
					break
				}
				s[i], s[j] = s[j], s[i]
			}
			left_len := j - lo + 1
			right_len := hi - j
			if left_len > right_len {
				stack[sp] = {lo = lo, hi = j, depth = depth}
				sp += 1
				lo = j + 1
			} else {
				stack[sp] = {lo = j + 1, hi = hi, depth = depth}
				sp += 1
				hi = j
			}
		}
		if hi > lo {
			direct_insertion_sort(s, lo, hi, ctx, less)
		}
		if sp == 0 {
			return
		}
		sp -= 1
		lo, hi, depth = stack[sp].lo, stack[sp].hi, stack[sp].depth
	}
}

@(private = "file")
direct_sort_entries :: #force_inline proc "contextless" (s: []Direct_Sort_Map_Entry($K), $sort_key_less: proc "contextless" (a, b: ^K) -> bool) #no_bounds_check {
	entry_less :: #force_inline proc "contextless" (_: struct{}, a, b: ^Direct_Sort_Map_Entry(K)) -> bool #no_bounds_check {
		return sort_key_less(&a.key, &b.key)
	}
	direct_introsort(s, struct{}{}, entry_less)
}

@(private, require_results)
direct_open_sorted_map :: #force_no_inline proc(
	$KEY_ORDER: Key_Order, plan: ^Plan, vf: ^Record, raw: runtime.Raw_Map, sorted_entries: ^[dynamic]Direct_Sort_Map_Entry($K), allocator: runtime.Allocator,
	$make_sort_key: proc "contextless" (dk: Direct_Key) -> (K, bool),
	$sort_key_less: proc "contextless" (a, b: ^K) -> bool,
) -> (nf: Direct_Frame, refusal: Marshal_Refusal, err: tape.Error) #no_bounds_check {
	store_entry :: #force_inline proc "contextless" (
		dst: []Direct_Sort_Map_Entry(K), idx: int, dk: Direct_Key, vs: uintptr, vs_cell: ^runtime.Map_Cell_Info, slot: int,
	) -> bool #no_bounds_check {
		key, kok := make_sort_key(dk)
		if !kok {
			return false
		}
		dst[idx] = {key = key, val = runtime.map_cell_index_dynamic(vs, vs_cell, uintptr(slot))}
		return true
	}

	mm := &plan.meta[vf.meta]
	info := mm.map_info
	ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw, info)
	val_rec := element_of(vf)
	mlen := runtime.map_len(raw)
	old_len := len(sorted_entries^)
	need := old_len + mlen
	mcap := runtime.map_cap(raw)
	if need > cap(sorted_entries^) && allocator.procedure == nil {
		return {}, .None, .Out_Of_Memory
	}
	if aerr := non_zero_resize(sorted_entries, need); aerr != nil || len(sorted_entries^) < need || raw_data(sorted_entries^) == nil {
		return {}, .None, aerr if aerr != nil else .Out_Of_Memory
	}
	dst := sorted_entries[old_len:need]
	when KEY_ORDER == .Text || KEY_ORDER == .Written || KEY_ORDER == .Length_First {
		if mm.key_kind == .String {
			LEN_FIRST :: KEY_ORDER != .Text
			keys_arr := ([^]string)(ks)
			inline_items: [256]Direct_Str_Sort_Item = ---
			items, heap_items, cerr := direct_collect_sorted_str_slots(LEN_FIRST, inline_items[:], keys_arr, hs, mlen, mcap, allocator)
			if cerr != nil {
				non_zero_resize(sorted_entries, old_len)
				return {}, .None, cerr
			}
			defer if len(heap_items) > 0 {
				delete(heap_items, allocator)
			}
			for it, idx in items {
				slot := int(it.slot)
				if !store_entry(dst, idx, {.Text, keys_arr[slot], 0}, vs, info.vs, slot) {
					non_zero_resize(sorted_entries, old_len)
					return {}, .No_Spelling, nil
				}
			}
			if len(items) != mlen {
				non_zero_resize(sorted_entries, old_len + len(items))
			}
			return Direct_Frame{r = val_rec, at = uintptr(old_len), left = old_len + len(items), step = old_len, mode = .Sorted}, .None, nil
		}
	}
	count := 0
	is_str := mm.key_kind == .String
	keys_arr := ([^]string)(ks)
	for slot in 0 ..< mcap {
		if !runtime.map_hash_is_valid(hs[slot]) {
			continue
		}
		dk := Direct_Key{.Text, keys_arr[slot], 0} if is_str else decode_map_key(plan, mm, runtime.map_cell_index_dynamic(ks, info.ks, uintptr(slot)))
		if !store_entry(dst, count, dk, vs, info.vs, slot) {
			non_zero_resize(sorted_entries, old_len)
			return {}, .No_Spelling, nil
		}
		count += 1
	}
	if count != mlen {
		non_zero_resize(sorted_entries, old_len + count)
	}
	direct_sort_entries(sorted_entries[old_len:old_len + count], sort_key_less)
	return Direct_Frame{r = val_rec, at = uintptr(old_len), left = old_len + count, step = old_len, mode = .Sorted}, .None, nil
}
