package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Direct-marshaler plan inspection helpers, sort-key utilities, fast key-byte copies, and out-of-line
// emitters for primitive lists, maps, bit sets, and rare scalars.

// Number of metadata slots in `plan` (upper bound on `struct_id` and `member_id` indices).
@(require_results)
plan_meta_count :: proc "contextless" (plan: ^Plan) -> int {
	return len(plan.meta)
}

// Visits every struct record in `plan`, calling `on_struct` with its opaque `Plan_Struct`, `struct_id`
// (its `End` record's meta index, `< plan_meta_count(plan)`), member count, and `^runtime.Type_Info`.
// Callers may deduplicate repeated struct references by `struct_id`.
// Invariant: struct records carry valid `first` and `meta` indices from `plan_make`.
@(require_results)
plan_for_each_struct :: proc(plan: ^Plan, ctx: ^$C, $on_struct: proc(ctx: ^C, plan: ^Plan, st: Plan_Struct, struct_id: u32, count: int, ti: ^runtime.Type_Info) -> $E) -> E #no_bounds_check {
	zero: E
	for &rec in plan.records {
		if rec.kind != .Struct && rec.kind != .Required {
			continue
		}
		scount := int(plan.meta[rec.meta].count)
		struct_id := intrinsics.ptr_offset(rec.first, scount).meta
		if err := on_struct(ctx, plan, Plan_Struct(rec.first), struct_id, scount, type_info_of(plan.meta[struct_id].type)); err != zero {
			return err
		}
	}
	return zero
}

// Compact 24-byte sorted map key for formats sorting map keys by decimal/text spelling (`json`, `yaml`, `msgpack`).
// `dec_len == 0` selects `text.s`; `1..=20` selects `dec.buf[:dec_len]`.
Text_Sort_Key :: struct #raw_union {
	text: struct {
		s:       string,
		pad:     [23 - size_of(string)]u8,
		dec_len: u8,
	},
	dec:  struct {
		buf:     [23]u8,
		dec_len: u8,
	},
}
#assert(size_of(Text_Sort_Key) == 24)

// Builds a `Text_Sort_Key` from `dk` (always succeeds).
make_text_sort_key :: #force_inline proc "contextless" (dk: Direct_Key) -> (k: Text_Sort_Key, ok: bool) #no_bounds_check {
	switch dk.kind {
	case .Text:
		k.text.s = dk.text
		k.text.dec_len = 0
	case .Int:
		tmp: [24]u8 = ---
		n := spell.put_i64(&tmp[0], i64(dk.raw))
		intrinsics.mem_copy_non_overlapping(&k.dec.buf[0], &tmp[0], n)
		k.dec.dec_len = u8(n)
	case .Uint:
		tmp: [24]u8 = ---
		n := spell.put_u64(&tmp[0], dk.raw)
		intrinsics.mem_copy_non_overlapping(&k.dec.buf[0], &tmp[0], n)
		k.dec.dec_len = u8(n)
	}
	return k, true
}

// Returns the string view of `k` (valid while `k` and its underlying string remain live).
@(require_results)
text_sort_key_str :: #force_inline proc "contextless" (k: ^Text_Sort_Key) -> string #no_bounds_check {
	return k.text.s if k.text.dec_len == 0 else string(k.dec.buf[:k.dec.dec_len])
}

// Byte-lexicographic comparator for `Text_Sort_Key` using 8-byte big-endian word loads on long keys.
text_sort_key_less :: #force_inline proc "contextless" (a, b: ^Text_Sort_Key) -> bool #no_bounds_check {
	return direct_str_tail_less(text_sort_key_str(a), text_sort_key_str(b), 0)
}

// Returns the serialized key name of member `field_idx` (`0 <= field_idx < count`) in `st`.
// Invariant: `field_idx < count` guarantees the record and its `meta` index are in bounds of `plan`.
@(require_results)
struct_member_info :: #force_inline proc "contextless" (plan: ^Plan, st: Plan_Struct, field_idx: int) -> string #no_bounds_check {
	return plan.meta[intrinsics.ptr_offset((^Record)(st), field_idx).meta].name
}

// Returns the child struct's `struct_id` (`< plan_meta_count(plan)`) and whether it is a list element
// (`.Slice`, `.Dynamic`, `.Array`) for member `field_idx` of `st`.
@(require_results)
struct_member_child_struct :: #force_inline proc "contextless" (plan: ^Plan, st: Plan_Struct, field_idx: int) -> (child_struct_id: u32, is_list: bool, ok: bool) #no_bounds_check {
	r := intrinsics.ptr_offset((^Record)(st), field_idx)
	#partial switch r.kind {
	case .Struct, .Required:
		return intrinsics.ptr_offset(r.first, plan.meta[r.meta].count).meta, false, true
	case .Slice, .Dynamic, .Array:
		elem := intrinsics.ptr_offset(r.first, -1)
		if elem.kind == .Struct || elem.kind == .Required {
			return intrinsics.ptr_offset(elem.first, plan.meta[elem.meta].count).meta, true, true
		}
	}
	return 0, false, false
}

// Shared no-op callbacks for `marshal_direct` emitters without key-after delimiters, plan prep, or map sorting.
marshal_noop_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	return p
}

marshal_noop_order :: #force_inline proc "contextless" (_: struct{}, _: u32) -> u32 {
	return 0
}

marshal_noop_prep :: #force_inline proc(_: ^$F, _: ^Plan, _: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
	return {}, nil, nil
}

marshal_noop_unprep :: #force_inline proc(_: ^$F) {}

marshal_noop_sort_key :: #force_inline proc "contextless" (_: Direct_Key) -> (struct{}, bool) {
	return {}, false
}

marshal_noop_sort_less :: #force_inline proc "contextless" (_, _: ^struct{}) -> bool {
	return false
}

// Copies pre-encoded key bytes `src[:size]` to `p` using a single-branch `<= 16` B fast path.
// Invariant: caller guarantees `>= 16` readable bytes at `src` (including tail pad) and `>= max(size, 16)` writable bytes at `p`.
@(require_results)
put_fast_bytes :: #force_inline proc "contextless" (p, src: [^]u8, size: int) -> int #no_bounds_check {
	if size <= 16 {
		intrinsics.unaligned_store((^u128)(p), intrinsics.unaligned_load((^u128)(src)))
		return size
	}
	return put_fast_bytes_long(p, src, size)
}

@(private = "file", cold, require_results)
put_fast_bytes_long :: #force_no_inline proc "contextless" (p, src: [^]u8, size: int) -> int #no_bounds_check {
	if size <= 32 {
		intrinsics.unaligned_store((^u128)(p), intrinsics.unaligned_load((^u128)(src)))
		intrinsics.unaligned_store((^u128)(p[size - 16:]), intrinsics.unaligned_load((^u128)(src[size - 16:])))
	} else {
		intrinsics.mem_copy_non_overlapping(p, src, size)
	}
	return size
}

// Writes `s` inline or via `put_string_sync`; when `ENSURE_ROOM` is true, guarantees `uintptr(p) <= uintptr(limit)`
// even when `put_string_sync` encountered a sticky error so subsequent writes (colon/value) stay inside scratch.
@(require_results)
direct_put_str :: #force_inline proc(
	w: ^$W, buf, p, limit: [^]u8, s: string, slop: int, $ENSURE_ROOM: bool,
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if wrote := put_string_inline(p, s); wrote > 0 {
		return buf, p[wrote:], limit, true
	}
	nbuf, np, nlimit, ok := put_string_sync(w, buf, p, limit, s, slop)
	if !ok {
		return nbuf, np, nlimit, false
	}
	when ENSURE_ROOM {
		if uintptr(np) > uintptr(nlimit) {
			nbuf, np, nlimit = grow(w, nbuf, np, slop, slop)
		}
	}
	return nbuf, np, nlimit, true
}

// Tight loop for `[]i64`, `[]f64`, `[N]i64`, `[N]f64` (keeps `buf, p, limit` in registers with no per-element frame dispatch).
// Returns `bad_idx = -1` on success (or sticky writer error), or the failing element index `>= 0` when `put_f64` refuses.
// Invariant: `uintptr(p) <= uintptr(limit)` reserves `>= slop` bytes for open/sep/element/close.
@(require_results)
direct_put_prim_list :: #force_no_inline proc(
	$T: typeid, data: uintptr, n: int, stride: uintptr, depth: int, w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	put_nonfinite: proc "contextless" (w: ^W, p: [^]u8, f: f64) -> ([^]u8, bool) = nil,
) -> ([^]u8, [^]u8, [^]u8, int) #no_bounds_check {
	buf, p, limit := buf0, p0, limit0
	p, _ = open_container(p, false, u64(n), false)
	aux := u32(0)
	ea := data
	for i in 0 ..< n {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = grow(w, buf, p, slop, slop)
			if has_err(w) {
				return buf, p, limit, -1
			}
		}
		grew: bool
		buf, p, limit, grew = put_sep(w, buf, p, limit, &aux, depth + 1)
		if grew && has_err(w) {
			return buf, p, limit, -1
		}
		when T == f64 {
			fok: bool
			f := (^f64)(ea)^
			if p, fok = put_f64(p, f); !fok {
				if put_nonfinite == nil {
					return buf, p, limit, i
				}
				if p, fok = put_nonfinite(w, p, f); !fok {
					return buf, p, limit, i
				}
			}
		} else {
			_ = i
			p = put_i64(p, (^i64)(ea)^)
		}
		ea += stride
	}
	buf, p, limit = close_container(w, buf, p, limit, false, 1, depth)
	return buf, p, limit, -1
}

// Tight loop for `map[string]i64` and `map[string]string` (unsorted, lexicographic when `SORTED && !LEN_FIRST`,
// or length-first canonical CBOR order `(len(s), lex)` when `SORTED && LEN_FIRST`).
// Invariant: `size_of(string)` (16/8) and `size_of(i64)` (8) both divide Odin's `runtime.MAP_CACHE_LINE_SIZE` (64),
// so Odin map cells have no inter-cell padding and `ks`/`vs` can be indexed directly as contiguous arrays.
#assert(runtime.MAP_CACHE_LINE_SIZE % size_of(string) == 0 && runtime.MAP_CACHE_LINE_SIZE % size_of(i64) == 0)
@(private, require_results)
direct_put_flat_string_map :: #force_no_inline proc(
	$SORTED, $LEN_FIRST: bool, info: ^runtime.Map_Info, raw: runtime.Raw_Map, mlen: int, is_i64: bool, depth: int, w: ^$W, buf0, p0, limit0: [^]u8, slop: int, allocator: runtime.Allocator,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_key_lead: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_key_after: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, bool, tape.Error) #no_bounds_check {
	emit_entry :: #force_inline proc(
		keys_arr: [^]string, vals_i64: [^]i64, vals_str: [^]string, slot: int, is_i64: bool, depth: int,
		w: ^W, buf0, p0, limit0: [^]u8, aux: ^u32, slop: int,
	) -> (buf, p, limit: [^]u8, ok, stop: bool) #no_bounds_check {
		buf, p, limit = buf0, p0, limit0
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = grow(w, buf, p, slop, slop)
			if has_err(w) {
				return buf, p, limit, true, true
			}
		}
		grew: bool
		buf, p, limit, grew = put_key_lead(w, buf, p, limit, aux, depth)
		if grew && has_err(w) {
			return buf, p, limit, true, true
		}
		buf, p, limit, ok = direct_put_str(w, buf, p, limit, keys_arr[slot], slop, true, put_string_inline, put_string_sync, grow)
		if !ok {
			return buf, p, limit, false, true
		}
		p = put_key_after(p)
		if is_i64 {
			p = put_i64(p, vals_i64[slot])
		} else {
			buf, p, limit, ok = direct_put_str(w, buf, p, limit, vals_str[slot], slop, false, put_string_inline, put_string_sync, grow)
			if !ok {
				return buf, p, limit, false, true
			}
		}
		return buf, p, limit, true, false
	}

	ks, vs, hs, _, _ := raw_map_kvh_data(raw, info)
	keys_arr, vals_i64, vals_str := ([^]string)(ks), ([^]i64)(vs), ([^]string)(vs)
	buf, p, limit := buf0, p0, limit0
	aux: u32
	when SORTED {
		inline_items: [DIRECT_INLINE_STR_SLOTS]Direct_Str_Sort_Item = ---
		items, heap_items, cerr := direct_collect_sorted_str_slots(LEN_FIRST, inline_items[:], keys_arr, hs, mlen, raw_map_cap(raw), allocator)
		if cerr != nil {
			return buf, p, limit, true, cerr
		}
		defer if len(heap_items) > 0 {
			delete(heap_items, allocator)
		}
		if len(items) == 0 {
			p, _ = open_container(p, true, 0, true)
			return buf, p, limit, true, nil
		}
		p, aux = open_container(p, true, u64(len(items)), false)
		for it in items {
			ok, stop: bool
			buf, p, limit, ok, stop = emit_entry(keys_arr, vals_i64, vals_str, int(it.slot), is_i64, depth, w, buf, p, limit, &aux, slop)
			if stop {
				return buf, p, limit, ok, nil
			}
		}
	} else {
		_ = allocator
		p, aux = open_container(p, true, u64(mlen), false)
		for i in 0 ..< raw_map_cap(raw) {
			if !raw_map_hash_valid(hs[i]) {
				continue
			}
			ok, stop: bool
			buf, p, limit, ok, stop = emit_entry(keys_arr, vals_i64, vals_str, i, is_i64, depth, w, buf, p, limit, &aux, slop)
			if stop {
				return buf, p, limit, ok, nil
			}
		}
	}
	buf, p, limit = close_container(w, buf, p, limit, true, aux, depth - 1)
	return buf, p, limit, true, nil
}

// Scalar-field parameters avoid passing 40-byte `Direct_Frame` by hidden stack pointer, keeping `cur` in registers in `marshal_direct`.
@(private, cold, require_results)
direct_step_map :: #force_no_inline proc(
	plan: ^Plan, rec: ^Record, at: uintptr, left, step0: int, aux0: u32, top: int, w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_key_lead: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_key_after: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
) -> (step: int, aux: u32, buf, p, limit: [^]u8, vf: ^Record, va: uintptr, res: Step_Result) #no_bounds_check {
	step, aux = step0, aux0
	buf, p, limit = buf0, p0, limit0
	m := &plan.meta[rec.meta]
	info := m.map_info
	raw := (^runtime.Raw_Map)(at)^
	ks, vs, hs, _, _ := raw_map_kvh_data(raw, info)
	i := step
	for i < left && !raw_map_hash_valid(hs[i]) {
		i += 1
	}
	if i >= left {
		buf, p, limit = close_container(w, buf, p, limit, true, aux, top - 1)
		return step, aux, buf, p, limit, nil, 0, .Closed
	}
	step = i + 1
	key := raw_map_cell_index(ks, info.ks, uintptr(i))
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = grow(w, buf, p, slop, slop)
	}
	buf, p, limit, _ = put_key_lead(w, buf, p, limit, &aux, top)
	ok: bool
	if m.key_kind == .String {
		buf, p, limit, ok = direct_put_str(w, buf, p, limit, (^string)(key)^, slop, true, put_string_inline, put_string_sync, grow)
	} else {
		buf, p, limit, ok = direct_put_non_string_key(plan, m, key, w, buf, p, limit, slop, grow, put_rare, put_string_inline, put_string_sync)
	}
	if !ok {
		return step, aux, buf, p, limit, nil, 0, .Refused
	}
	p = put_key_after(p)
	return step, aux, buf, p, limit, element_of(rec), raw_map_cell_index(vs, info.vs, uintptr(i)), .Value
}

// Emits all remaining set bits of a `.Bit_Set` frame in one tight loop, then closes the sequence.
@(private, cold, require_results)
direct_drain_bits :: #force_no_inline proc(
	plan: ^Plan, rec: ^Record, at: uintptr, left, step: int, aux0: u32, top: int, w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("bit_set byte indexing requires little-endian")
	}
	aux := aux0
	buf, p, limit = buf0, p0, limit0
	mm := &plan.meta[rec.meta]
	elem_meta := &plan.meta[element_of(rec).meta]
	for i := step; i < left; i += 1 {
		if ((^u8)(at + uintptr(i >> 3))^ >> uint(i & 7)) & 1 == 0 {
			continue
		}
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = grow(w, buf, p, slop, slop)
			if has_err(w) {
				return buf, p, limit, true
			}
		}
		grew: bool
		buf, p, limit, grew = put_sep(w, buf, p, limit, &aux, top)
		if grew && has_err(w) {
			return buf, p, limit, true
		}
		eok: bool
		buf, p, limit, eok = direct_put_enum_scalar(plan, elem_meta, mm.lower + i64(i), w, buf, p, limit, slop, grow, put_i64, put_rare, put_string_inline, put_string_sync)
		if !eok {
			return buf, p, limit, false
		}
	}
	buf, p, limit = close_container(w, buf, p, limit, false, aux, top - 1)
	return buf, p, limit, true
}

// Writes a non-string map key (integer or enum). Routes `.Text` enum keys through `direct_put_str(..., ENSURE_ROOM = true)`
// so subsequent colon/value writes remain in scratch even if `put_string_sync` tripped a sticky `out.err`.
@(private = "file", cold, require_results)
direct_put_non_string_key :: proc(
	plan: ^Plan, m: ^Meta, key: uintptr, w: ^$W, buf, p, limit: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	dk := decode_map_key(plan, m, key)
	if dk.kind == .Text {
		return direct_put_str(w, buf, p, limit, dk.text, slop, true, put_string_inline, put_string_sync, grow)
	}
	kind := Direct_Scalar_Kind.Key_Int if dk.kind == .Int else Direct_Scalar_Kind.Key_Uint
	np, ok := put_rare(p, {kind, dk.raw, ""})
	return buf, np, limit, ok
}

@(private = "file", cold, require_results)
direct_put_enum_scalar :: proc(
	plan: ^Plan, m: ^Meta, value: i64, w: ^$W, buf, p, limit: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if name, ok := enum_lookup_name(plan, m.enum_info, value); ok {
		return direct_put_str(w, buf, p, limit, name, slop, false, put_string_inline, put_string_sync, grow)
	}
	if .Signed in m.flags {
		return buf, put_i64(p, value), limit, true
	}
	np, ok := put_rare(p, {.U64, u64(value), ""})
	return buf, np, limit, ok
}

// Emits cold scalar kinds (plus `.String`/`.I64`/`.F64`/`.Bool` when unwrapped from a wrapper).
// Invariant: caller guarantees `>= SLOP` writable bytes at `p` (`SLOP >= 64` covers every formatted scalar/timestamp).
// Writes quote-wrapped `.Time`, `.Key_Int`, or `.Key_Uint` scalar using quote byte `Q`.
put_quoted_rare :: #force_inline proc "contextless" (p: [^]u8, s: Direct_Scalar, $Q: u8) -> ([^]u8, bool) #no_bounds_check {
	#partial switch s.kind {
	case .Time:
		p[0] = Q
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(s.text), len(s.text))
		p[1 + len(s.text)] = Q
		return p[len(s.text) + 2:], true
	case .Key_Int:
		p[0] = Q
		n := spell.put_i64(p[1:], i64(s.raw))
		p[1 + n] = Q
		return p[n + 2:], true
	case .Key_Uint:
		p[0] = Q
		n := spell.put_u64(p[1:], s.raw)
		p[1 + n] = Q
		return p[n + 2:], true
	}
	return p, false
}

@(private, cold, require_results)
direct_put_rare_scalar :: #force_no_inline proc(
	$RAW_TIME: bool, plan: ^Plan, vf: ^Record, va: uintptr, w: ^$W, buf, p, limit: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	put_nonfinite: proc "contextless" (w: ^W, p: [^]u8, f: f64) -> ([^]u8, bool) = nil,
) -> ([^]u8, [^]u8, [^]u8, Marshal_Refusal, tape.Error) #no_bounds_check {
	p := p
	m := &plan.meta[vf.meta]
	#partial switch vf.kind {
	case .String:
		nbuf, np, nlimit, ok := direct_put_str(w, buf, p, limit, (^string)(va)^, slop, false, put_string_inline, put_string_sync, grow)
		return nbuf, np, nlimit, .None if ok else .No_Spelling, nil
	case .I64:
		p = put_i64(p, (^i64)(va)^)
	case .F64:
		f := (^f64)(va)^
		np, ok := put_f64(p, f)
		if !ok {
			if put_nonfinite == nil {
				return buf, np, limit, .No_Spelling, nil
			}
			if np, ok = put_nonfinite(w, np, f); !ok {
				return buf, np, limit, .No_Spelling, nil
			}
		}
		p = np
	case .Bool:
		p = put_bool(p, (^bool)(va)^)
	case .I8, .I16, .I32:
		sz := int(m.size)
		p = put_i64(p, sign_extend(read_size(va, sz), sz))
	case .U8, .U16, .U32, .U64:
		np, ok := put_rare(p, {.U64, read_size(va, int(m.size)), ""})
		if !ok {
			return buf, np, limit, .No_Spelling, nil
		}
		p = np
	case .F32:
		f := (^f32)(va)^
		np, ok := put_rare(p, {.F32, u64(transmute(u32)f), ""})
		if !ok {
			if put_nonfinite == nil {
				return buf, np, limit, .No_Spelling, nil
			}
			if np, ok = put_nonfinite(w, np, f64(f)); !ok {
				return buf, np, limit, .No_Spelling, nil
			}
		}
		p = np
	case .Bool_Wide:
		p = put_bool(p, read_size(va, int(m.size)) != 0)
	case .Enum:
		signed := .Signed in m.flags
		raw := read_size(va, int(m.size))
		v := sign_extend(raw, int(m.size)) if signed else i64(raw)
		nbuf, np, nlimit, ok := direct_put_enum_scalar(plan, m, v, w, buf, p, limit, slop, grow, put_i64, put_rare, put_string_inline, put_string_sync)
		return nbuf, np, nlimit, .None if ok else .No_Spelling, nil
	case .Time:
		when RAW_TIME {
			np, pok := put_rare(p, {.Time, read_size(va, size_of(i64)), ""})
			if !pok {
				return buf, np, limit, .No_Spelling, nil
			}
			p = np
		} else {
			tbuf: [SCALAR_ROOM]u8 = ---
			text, ok := format_time_utc(va, &tbuf)
			if !ok {
				return buf, p, limit, .None, tape.Bad_Option{"time"}
			}
			np, pok := put_rare(p, {.Time, 0, text})
			if !pok {
				return buf, np, limit, .No_Spelling, nil
			}
			p = np
		}
	case .Raw:
		return buf, p, limit, .None, tape.Bad_Option{"raw"}
	case:
		return buf, p, limit, .None, tape.Bad_Option{"type"}
	}
	return buf, p, limit, .None, nil
}
