package typed

import "base:intrinsics"
import "base:runtime"
import "core:time"
import "stury:lib/core/tape"

#assert(size_of(time.Time) == size_of(i64) && offset_of(time.Time, _nsec) == 0)

// Format-agnostic direct marshaler specialized at compile time on format emitter callbacks.
// Keeps `Plan`, `Record`, and `Meta` private to `package typed` while allowing formats (JSON, CBOR, etc.)
// to emit wire bytes straight into their output buffer with zero runtime format branching, zero token-sequence
// overhead, and format-owned punctuation, quoting, numeric encoding, and key sorting.

// Why `marshal_direct` refused a value (matches `write.Refusal` without importing `lib/ops/write`).
Marshal_Refusal :: enum u8 {
	None,
	No_Spelling,
	Malformed,
}

// Key ordering mode for maps and structs in `marshal_direct`.
Key_Order :: enum u8 {
	None,
	Text,
	Length_First,
	Written,
}

// Kind of a decoded map key handed to format callbacks.
Direct_Key_Kind :: enum u8 {
	Text,
	Int,
	Uint,
}

// Decoded map key: `text` for `.Text`, `i64(raw)` for `.Int`, `raw` for `.Uint`.
Direct_Key :: struct {
	kind: Direct_Key_Kind,
	text: string,
	raw:  u64,
}
when size_of(uintptr) == 8 {
	#assert(size_of(Direct_Key) == 32)
}

// Kind of a cold scalar handed to `$put_rare`.
Direct_Scalar_Kind :: enum u8 {
	U64,
	F32,
	Time,
	Key_Int,
	Key_Uint,
}

// Cold scalar value handed to `$put_rare`: `raw` holds `u64`, `u64(transmute(u32)f32)`, bit-pattern of `i64`/`u64`,
// or `u64(time.Time._nsec)` when `RAW_TIME` is true; `text` holds formatted UTC RFC 3339 for `.Time` otherwise.
Direct_Scalar :: struct {
	kind: Direct_Scalar_Kind,
	raw:  u64,
	text: string,
}

// Opaque handle to a struct's planned member block, valid for the lifetime of its `Plan`.
Plan_Struct :: distinct rawptr

// Number of metadata slots in `plan` (strict upper bound on `struct_id` and `member_id` indices).
@(require_results)
plan_meta_count :: proc "contextless" (plan: ^Plan) -> int {
	return len(plan.meta)
}

// Whether `plan` contains any struct type (including empty structs, which still allocate a slot table).
@(require_results)
plan_has_structs :: proc "contextless" (plan: ^Plan) -> bool {
	return len(plan.slots) > 0
}

// Visits every struct record in `plan`, calling `on_struct` with its opaque `Plan_Struct`, `struct_id`
// (its `End` record's meta index, `< plan_meta_count(plan)`), and member count. Callers may deduplicate
// repeated struct references by `struct_id`.
// Invariant: struct records carry valid `first` and `meta` indices from `plan_make`.
@(require_results)
plan_for_each_struct :: proc(plan: ^Plan, ctx: ^$C, $on_struct: proc(ctx: ^C, plan: ^Plan, st: Plan_Struct, struct_id: u32, count: int) -> $E) -> E #no_bounds_check {
	for &rec in plan.records {
		if rec.kind != .Struct && rec.kind != .Required {
			continue
		}
		scount := int(plan.meta[rec.meta].count)
		struct_id := intrinsics.ptr_offset(rec.first, scount).meta
		if err := on_struct(ctx, plan, Plan_Struct(rec.first), struct_id, scount); err != nil {
			return err
		}
	}
	return nil
}

// Returns the metadata id and serialized key name of member `field_idx` (`0 <= field_idx < count`) in `st`.
// Invariant: `field_idx < count` guarantees the record and its `meta` index are in bounds of `plan`.
@(require_results)
struct_member_info :: #force_inline proc "contextless" (plan: ^Plan, st: Plan_Struct, field_idx: int) -> (member_id: u32, name: string) #no_bounds_check {
	member := intrinsics.ptr_offset((^Record)(st), field_idx)
	return member.meta, plan.meta[member.meta].name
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

@(private)
Direct_Frame_Mode :: enum u16 {
	Root,
	Struct,
	List,
	Map,
	Bits,
	Sorted,
}

@(private)
Direct_Frame_Flag :: enum u16 {
	Has_Omit,
}

@(private)
Direct_Frame_Flags :: bit_set[Direct_Frame_Flag; u16]

@(private)
Direct_Frame :: struct {
	r:     ^Record,
	at:    uintptr, // Struct/Map/Bits: value addr; List: next element addr; Sorted: saved `len(sorted_entries)`
	left:  int,     // List/Sorted/Struct(sorted): remaining/end count; Map/Bits: slot/bit cap
	step:  int,     // List: elem stride; Map/Bits/Sorted/Struct(sorted): cursor index
	aux:   u32,     // format-owned state (e.g. JSON lead/0-1)
	mode:  Direct_Frame_Mode,
	flags: Direct_Frame_Flags,
}
when size_of(uintptr) == 8 {
	#assert(size_of(Direct_Frame) == 40)
} else {
	#assert(size_of(Direct_Frame) == 24)
}

@(private)
Step_Result :: enum u8 {
	Value,
	Closed,
	Refused,
}

// Format-agnostic direct marshaler. Walks `value` of type `T` by `plan` (building and freeing a one-shot plan under
// `tag_key` and `keys` when `plan == nil`) and emits wire bytes via compile-time `$` callbacks.
//
// Callback contracts:
// - `SLOP`: guaranteed writable bytes ahead of `p` whenever `uintptr(p) <= uintptr(limit)`. Must cover the largest
//   uninterrupted inline write (open/close container, fast key, lead/indent, or leaf scalar).
// - `buf_state(w, slop)`: returns `(buf, p, limit)` with `limit = buf + max(size - slop, 0)`.
// - `sync_cursor(w, buf, p)`: writes `ptr_sub(p, buf)` back to `w`'s cursor.
// - `grow(w, buf, p, need, slop)`: syncs cursor, ensures `>= need` writable bytes (on sticky error returns scratch
//   with `p <= limit`), and returns refreshed `(buf, p, limit)`.
// - `has_err(w)`: whether `w` recorded a sticky I/O or allocator error.
// - `put_string_inline(p, s)`: writes short clean `s` at `p` and returns bytes written (`> 0`), or `0` to delegate.
// - `put_string_sync(w, buf, p, limit, s, slop)`: syncs cursor, writes `s`, refreshes `(buf, p, limit)` (including on `!ok`,
//   never returning stale freed pointers), and returns `ok = false` on unspellable text (e.g. invalid UTF-8).
// - `put_sep`/`put_key_lead`: emit separator/lead (and optional pretty indent); return `grew = true` only if `grow`
//   or an out-of-line writer path ran so loops can break on sticky `has_err(w)` with zero cost on the inline path.
// - `put_null`, `put_bool`, `put_i64`, `put_f64`, `put_rare`, `open_container`, `put_key_after`: write inline at `p`
//   within `SLOP` bytes. `put_f64` and `put_rare` return `ok = false` on `.No_Spelling` (e.g. non-finite JSON float).
// - `USE_PREENCODED_KEYS`: when true, struct members with `r.key_size != 0` call `put_fast_key` with `plan.strings`
//   bytes (guaranteed non-`.End`, non-omittable, `>= 16` B readable pad); all other members call `put_member_key`.
// - `NEEDS_COUNT`: when true, containers compute exact non-omitted counts before `open_container` and skip frames
//   for empty containers.
// - `HAS_STRUCT_PREP`: when true, `prep_plan`/`unprep_plan` precompute format-owned struct key state (`PV`) and,
//   when `KEY_ORDER != .None`, per-struct sorted member index offsets returned by `struct_order_base(pv, struct_id)`
//   indexing into `sidx`. When false and `KEY_ORDER == .Text`, struct blocks are insertion-sorted natively by name.
// - `RAW_TIME`: optional compile-time flag (defaults to `false`). When true, `.Time` skips `format_time_utc` and
//   hands `Direct_Scalar{kind = .Time, raw = u64(t._nsec)}` directly to `put_rare`.
marshal_direct :: proc {
	marshal_direct_std,
	marshal_direct_raw_time,
}

@(require_results)
marshal_direct_std :: #force_inline proc(
	value: rawptr, T: typeid, tag_key: string, plan: ^Plan, w: ^$W,
	$SLOP: int, $KEY_ORDER: Key_Order, $NEEDS_COUNT, $USE_PREENCODED_KEYS, $HAS_STRUCT_PREP: bool,
	$buf_state: proc "contextless" (w: ^W, slop: int) -> (buf, p, limit: [^]u8),
	$sync_cursor: proc "contextless" (w: ^W, buf, p: [^]u8),
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> (new_buf, new_p, new_limit: [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_key_lead: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_key_after: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, pv: $PV, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool),
	$prep_plan: proc(w: ^W, plan: ^Plan, allocator: runtime.Allocator) -> (pv: PV, sidx: [^]u32, err: runtime.Allocator_Error),
	$unprep_plan: proc(w: ^W),
	$struct_order_base: proc "contextless" (pv: PV, struct_id: u32) -> u32,
	$make_sort_key: proc "contextless" (dk: Direct_Key) -> (key: $K, ok: bool),
	$sort_key_less: proc "contextless" (a, b: ^K) -> bool,
	$put_sort_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^K) -> ([^]u8, [^]u8, [^]u8, bool),
	allocator := context.allocator,
	keys: Key_Encoder = nil,
) -> (refusal: Marshal_Refusal, err: tape.Error) #no_bounds_check {
	return marshal_direct_raw_time(
		value, T, tag_key, plan, w,
		SLOP, KEY_ORDER, NEEDS_COUNT, USE_PREENCODED_KEYS, HAS_STRUCT_PREP, false,
		buf_state, sync_cursor, grow, has_err,
		put_null, put_bool, put_i64, put_f64, put_rare,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_key_lead, put_key_after,
		put_fast_key, put_member_key,
		prep_plan, unprep_plan, struct_order_base,
		make_sort_key, sort_key_less, put_sort_key,
		allocator, keys,
	)
}

@(require_results)
marshal_direct_raw_time :: proc(
	value: rawptr, T: typeid, tag_key: string, plan: ^Plan, w: ^$W,
	$SLOP: int, $KEY_ORDER: Key_Order, $NEEDS_COUNT, $USE_PREENCODED_KEYS, $HAS_STRUCT_PREP, $RAW_TIME: bool,
	$buf_state: proc "contextless" (w: ^W, slop: int) -> (buf, p, limit: [^]u8),
	$sync_cursor: proc "contextless" (w: ^W, buf, p: [^]u8),
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> (new_buf, new_p, new_limit: [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_key_lead: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_key_after: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, pv: $PV, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool),
	$prep_plan: proc(w: ^W, plan: ^Plan, allocator: runtime.Allocator) -> (pv: PV, sidx: [^]u32, err: runtime.Allocator_Error),
	$unprep_plan: proc(w: ^W),
	$struct_order_base: proc "contextless" (pv: PV, struct_id: u32) -> u32,
	$make_sort_key: proc "contextless" (dk: Direct_Key) -> (key: $K, ok: bool),
	$sort_key_less: proc "contextless" (a, b: ^K) -> bool,
	$put_sort_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^K) -> ([^]u8, [^]u8, [^]u8, bool),
	allocator := context.allocator,
	keys: Key_Encoder = nil,
) -> (refusal: Marshal_Refusal, err: tape.Error) #no_bounds_check {
	SORT_KEYS :: KEY_ORDER != .None
	#assert(!SORT_KEYS || HAS_STRUCT_PREP || KEY_ORDER == .Text, "non-.Text key ordering requires HAS_STRUCT_PREP")
	made: Plan
	plan := plan
	if plan, err = resolve_marshal_plan(value, T, tag_key, plan, &made, allocator, keys); err != nil {
		return .None, err
	}
	defer if plan == &made {
		plan_destroy(&made)
	}
	prep_view: PV
	struct_sidx: [^]u32
	when HAS_STRUCT_PREP {
		perr: runtime.Allocator_Error
		prep_view, struct_sidx, perr = prep_plan(w, plan, allocator)
		if perr != nil {
			unprep_plan(w)
			return .None, perr
		}
		defer unprep_plan(w)
	}
	when SORT_KEYS {
		inline_sfirst: [DIRECT_INLINE_STRUCTS]^Record = ---
		inline_srecs: [DIRECT_INLINE_RECS]Record = ---
		sstructs := Direct_Sorted_Structs{
			first_inline = inline_sfirst[:],
			recs_inline  = inline_srecs[:],
		}
		sorted_first: [^]^Record
		serr: runtime.Allocator_Error
		sorted_first, serr = direct_build_sorted_structs(HAS_STRUCT_PREP, &sstructs, plan, prep_view, struct_sidx, struct_order_base, allocator)
		if serr != nil {
			direct_sorted_structs_destroy(&sstructs)
			return .None, serr
		}
		defer direct_sorted_structs_destroy(&sstructs)
	} else {
		_ = struct_sidx
	}
	when USE_PREENCODED_KEYS {
		keys := raw_data(plan.strings)
	}
	inline_frames: [INLINE_FRAMES]Direct_Frame = ---
	frames := raw_data(inline_frames[:])
	top, cap_frames := 0, INLINE_FRAMES
	defer free_frames(frames, cap_frames, allocator)
	when SORT_KEYS {
		sorted_entries: [dynamic]Direct_Sort_Map_Entry(K)
		sorted_entries.allocator = allocator
		defer delete(sorted_entries)
	}
	buf, p, limit := buf_state(w, SLOP)
	// `plan.root - 1` is the root value record (`plan.root` points one past it for unmarshal's `b[-1]` convention).
	cur := Direct_Frame{r = intrinsics.ptr_offset(plan.root, -1), at = uintptr(value), left = 1, mode = .Root}

	next: for {
		vf: ^Record
		va: uintptr
		pop_cur := false
		if cur.mode == .Struct {
			when USE_PREENCODED_KEYS {
				// Fast path: `r.key_size != 0` guarantees `r.kind != .End`, non-omittable, and pre-encoded key in `plan.strings`.
				r := cur.r
				ks := int(r.key_size)
				if ks != 0 {
					cur.r = intrinsics.ptr_offset(r, 1)
					if uintptr(p) > uintptr(limit) {
						buf, p, limit = grow(w, buf, p, SLOP, SLOP)
					}
					buf, p, limit = put_fast_key(w, buf, p, limit, &cur.aux, top, keys[uint(r.key_off):], ks)
					vf, va = r, cur.at + uintptr(r.offset)
				} else {
					for r.kind != .End && r.key_size == 0 && member_omitted(plan, r, cur.at + uintptr(r.offset)) {
						r = intrinsics.ptr_offset(r, 1)
					}
					if r.kind != .End {
						cur.r = intrinsics.ptr_offset(r, 1)
						if uintptr(p) > uintptr(limit) {
							buf, p, limit = grow(w, buf, p, SLOP, SLOP)
						}
						if r.key_size != 0 {
							buf, p, limit = put_fast_key(w, buf, p, limit, &cur.aux, top, keys[uint(r.key_off):], int(r.key_size))
						} else {
							ok: bool
							buf, p, limit, ok = put_member_key(w, prep_view, buf, p, limit, &cur.aux, top, plan.meta[r.meta].name, r.meta)
							if !ok {
								sync_cursor(w, buf, p)
								return .No_Spelling, nil
							}
						}
						vf, va = r, cur.at + uintptr(r.offset)
					}
				}
			} else {
				member: ^Record
				r := cur.r
				if .Has_Omit in cur.flags {
					for r.kind != .End && member_omitted(plan, r, cur.at + uintptr(r.offset)) {
						r = intrinsics.ptr_offset(r, 1)
					}
				}
				if r.kind != .End {
					member = r
					cur.r = intrinsics.ptr_offset(r, 1)
				}
				if member != nil {
					if uintptr(p) > uintptr(limit) {
						buf, p, limit = grow(w, buf, p, SLOP, SLOP)
					}
					ok: bool
					buf, p, limit, ok = put_member_key(w, prep_view, buf, p, limit, &cur.aux, top, plan.meta[member.meta].name, member.meta)
					if !ok {
						sync_cursor(w, buf, p)
						return .No_Spelling, nil
					}
					vf, va = member, cur.at + uintptr(member.offset)
				}
			}
			if vf == nil {
				buf, p, limit = close_container(w, buf, p, limit, true, cur.aux, top - 1)
				// Reuse this struct frame for the next element of a list of structs without pop/push.
				up := &frames[top - 1]
				if up.mode == .List && up.left > 0 && (up.r.kind == .Struct || up.r.kind == .Required) && !has_err(w) {
					up.left -= 1
					when !USE_PREENCODED_KEYS {
						if uintptr(p) > uintptr(limit) {
							buf, p, limit = grow(w, buf, p, SLOP, SLOP)
						}
					}
					aux_one := u32(1)
					buf, p, limit, _ = put_sep(w, buf, p, limit, &aux_one, top - 1)
					first := (^Record)(uintptr(cur.step)) when SORT_KEYS else up.r.first
					when NEEDS_COUNT {
						cnt := count_struct_members(plan, first, up.at) if .Has_Omit in cur.flags else u64(plan.meta[up.r.meta].count)
						p, _ = open_container(p, true, cnt, cnt == 0)
						if cnt > 0 {
							cur.r, cur.at = first, up.at
						}
					} else {
						init_aux: u32
						p, init_aux = open_container(p, true, 0, false)
						cur.r, cur.at, cur.aux = first, up.at, init_aux
					}
					up.at += uintptr(up.step)
					continue next
				}
				pop_cur = true
			}
		} else if cur.mode == .List {
			if cur.left == 0 {
				buf, p, limit = close_container(w, buf, p, limit, false, 1, top - 1)
				pop_cur = true
			} else {
				cur.left -= 1
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = grow(w, buf, p, SLOP, SLOP)
				}
				buf, p, limit, _ = put_sep(w, buf, p, limit, &cur.aux, top)
				vf, va = cur.r, cur.at
				cur.at += uintptr(cur.step)
			}
		} else {
			#partial switch cur.mode {
			case .Root:
				if cur.left == 0 {
					sync_cursor(w, buf, p)
					return .None, nil
				}
				cur.left = 0
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = grow(w, buf, p, SLOP, SLOP)
				}
				vf, va = cur.r, cur.at
			case .Map:
				res: Step_Result
				cur.step, cur.aux, buf, p, limit, vf, va, res = direct_step_map(plan, cur.r, cur.at, cur.left, cur.step, cur.aux, top, w, buf, p, limit, SLOP, grow, put_key_lead, put_key_after, put_rare, put_string_inline, put_string_sync, close_container)
				if res == .Refused {
					sync_cursor(w, buf, p)
					return .No_Spelling, nil
				}
				pop_cur = res == .Closed
			case .Bits:
				ok: bool
				buf, p, limit, ok = direct_drain_bits(plan, cur.r, cur.at, cur.left, cur.step, cur.aux, top, w, buf, p, limit, SLOP, grow, has_err, put_sep, put_i64, put_rare, put_string_inline, put_string_sync, close_container)
				if !ok {
					sync_cursor(w, buf, p)
					return .No_Spelling, nil
				}
				pop_cur = true
			case .Sorted:
				when SORT_KEYS {
					res: Step_Result
					cur.step, cur.aux, buf, p, limit, vf, va, res = direct_step_sorted(cur.r, cur.at, cur.left, cur.step, cur.aux, top, &sorted_entries, w, buf, p, limit, SLOP, grow, put_sort_key, close_container)
					if res == .Refused {
						sync_cursor(w, buf, p)
						return .No_Spelling, nil
					}
					pop_cur = res == .Closed
				}
			}
		}
		if pop_cur {
			top -= 1
			cur = frames[top]
			if has_err(w) {
				sync_cursor(w, buf, p)
				return .None, nil
			}
			continue next
		}

		// Hot scalar dispatch before wrapper unwrap so LLVM does not hoist wrapper checks above `.String`/`.I64`/`.F64`/`.Bool`.
		if vf.kind == .String {
			ok: bool
			buf, p, limit, ok = direct_put_str(w, buf, p, limit, (^string)(va)^, SLOP, false, put_string_inline, put_string_sync, grow)
			if !ok {
				sync_cursor(w, buf, p)
				return .No_Spelling, nil
			}
			continue next
		}
		if vf.kind == .I64 {
			p = put_i64(p, (^i64)(va)^)
			continue next
		}
		if vf.kind == .F64 {
			ok: bool
			if p, ok = put_f64(p, (^f64)(va)^); !ok {
				sync_cursor(w, buf, p)
				return .No_Spelling, nil
			}
			continue next
		}
		if vf.kind == .Bool {
			p = put_bool(p, (^bool)(va)^)
			continue next
		}

		#partial switch vf.kind {
		case .I32:
			p = put_i64(p, i64((^i32)(va)^))
			continue next
		case .U16:
			np, ok := put_rare(p, {.U64, u64((^u16)(va)^), ""})
			if !ok {
				sync_cursor(w, buf, np)
				return .No_Spelling, nil
			}
			p = np
			continue next
		case .U32:
			np, ok := put_rare(p, {.U64, u64((^u32)(va)^), ""})
			if !ok {
				sync_cursor(w, buf, np)
				return .No_Spelling, nil
			}
			p = np
			continue next
		}

		if vf.kind == .Maybe || vf.kind == .Ptr || vf.kind == .Union {
			nrec, nat, is_null, uok := direct_unwrap_wrapper(plan, vf, va)
			if !uok {
				sync_cursor(w, buf, p)
				return .Malformed, nil
			}
			if is_null {
				p = put_null(p)
				continue next
			}
			vf, va = nrec, nat
		}

		#partial switch vf.kind {
		case .Struct, .Required, .Slice, .Dynamic, .Array, .Map, .Bit_Set:
			if top >= tape.DEFAULT_DEPTH {
				sync_cursor(w, buf, p)
				return .Malformed, nil
			}
			#partial switch vf.kind {
			case .Struct, .Required:
				has_omit := .Has_Omit in plan.meta[vf.meta].flags
				first := vf.first
				when SORT_KEYS {
					scount := int(plan.meta[vf.meta].count)
					end_meta := intrinsics.ptr_offset(vf.first, scount).meta
					first = sorted_first[end_meta]
				}
				cnt := u64(0)
				when NEEDS_COUNT {
					cnt = count_struct_members(plan, first, va) if has_omit else u64(plan.meta[vf.meta].count)
					if cnt == 0 {
						p, _ = open_container(p, true, 0, true)
						continue next
					}
				}
				if !push_frame(&frames, &top, &cap_frames, cur, allocator, &err) {
					sync_cursor(w, buf, p)
					return .None, err
				}
				init_aux: u32
				p, init_aux = open_container(p, true, cnt, false)
				when SORT_KEYS {
					cur = Direct_Frame{r = first, at = va, step = int(uintptr(first)), aux = init_aux, mode = .Struct, flags = {.Has_Omit} if has_omit else {}}
				} else {
					cur = Direct_Frame{r = first, at = va, aux = init_aux, mode = .Struct, flags = {.Has_Omit} if has_omit else {}}
				}
			case .Slice, .Dynamic, .Array:
				data, n := list_data_len(plan, vf, va)
				if n == 0 {
					p, _ = open_container(p, false, 0, true)
				} else {
					elem := element_of(vf)
					if elem.kind == .F64 || elem.kind == .I64 {
						lref: Marshal_Refusal
						if elem.kind == .F64 {
							buf, p, limit, lref = direct_put_prim_list(f64, data, n, uintptr(elem.stride), top, w, buf, p, limit, SLOP, grow, has_err, open_container, close_container, put_sep, put_i64, put_f64)
						} else {
							buf, p, limit, lref = direct_put_prim_list(i64, data, n, uintptr(elem.stride), top, w, buf, p, limit, SLOP, grow, has_err, open_container, close_container, put_sep, put_i64, put_f64)
						}
						if lref != .None || has_err(w) {
							sync_cursor(w, buf, p)
							return lref, nil
						}
					} else {
						if !push_frame(&frames, &top, &cap_frames, cur, allocator, &err) {
							sync_cursor(w, buf, p)
							return .None, err
						}
						p, _ = open_container(p, false, u64(n), false)
						cur = Direct_Frame{r = elem, at = data, left = n, step = int(elem.stride), aux = 0, mode = .List}
					}
				}
			case .Map:
				raw := (^runtime.Raw_Map)(va)^
				mlen := runtime.map_len(raw)
				if mlen == 0 {
					p, _ = open_container(p, true, 0, true)
				} else {
					mm := &plan.meta[vf.meta]
					elem := element_of(vf)
					if mm.key_kind == .String && (elem.kind == .I64 || elem.kind == .String) {
						LEN_FIRST :: KEY_ORDER == .Written || KEY_ORDER == .Length_First
						ok: bool
						merr: tape.Error
						buf, p, limit, ok, merr = direct_put_flat_string_map(SORT_KEYS, LEN_FIRST, mm.map_info, raw, mlen, elem.kind == .I64, top + 1, w, buf, p, limit, SLOP, allocator, grow, has_err, open_container, close_container, put_key_lead, put_key_after, put_i64, put_string_inline, put_string_sync)
						if merr != nil {
							sync_cursor(w, buf, p)
							return .None, merr
						}
						if !ok {
							sync_cursor(w, buf, p)
							return .No_Spelling, nil
						}
						if has_err(w) {
							sync_cursor(w, buf, p)
							return .None, nil
						}
						continue next
					}
					when SORT_KEYS {
						nf, mref, merr := direct_open_sorted_map(KEY_ORDER, plan, vf, raw, &sorted_entries, allocator, make_sort_key, sort_key_less)
						if mref != .None || merr != nil {
							sync_cursor(w, buf, p)
							return mref, merr
						}
						if !push_frame(&frames, &top, &cap_frames, cur, allocator, &err) {
							sync_cursor(w, buf, p)
							return .None, err
						}
						init_aux: u32
						p, init_aux = open_container(p, true, u64(nf.left - nf.step), false)
						nf.aux = init_aux
						cur = nf
					} else {
						if !push_frame(&frames, &top, &cap_frames, cur, allocator, &err) {
							sync_cursor(w, buf, p)
							return .None, err
						}
						init_aux: u32
						p, init_aux = open_container(p, true, u64(mlen), false)
						cur = Direct_Frame{r = vf, at = va, left = runtime.map_cap(raw), step = 0, aux = init_aux, mode = .Map}
					}
				}
			case .Bit_Set:
				when ODIN_ENDIAN != .Little {
					#panic("bit_set byte indexing requires little-endian")
				}
				mm := &plan.meta[vf.meta]
				bit_limit := min(int(mm.count), int(mm.size) * 8)
				cnt := u64(0)
				when NEEDS_COUNT {
					for b in 0 ..< bit_limit {
						if ((^u8)(va + uintptr(b >> 3))^ >> uint(b & 7)) & 1 != 0 {
							cnt += 1
						}
					}
					if cnt == 0 {
						p, _ = open_container(p, false, 0, true)
						continue next
					}
				}
				if !push_frame(&frames, &top, &cap_frames, cur, allocator, &err) {
					sync_cursor(w, buf, p)
					return .None, err
				}
				p, _ = open_container(p, false, cnt, false)
				cur = Direct_Frame{r = vf, at = va, left = bit_limit, step = 0, aux = 0, mode = .Bits}
			}
		case:
			rref: Marshal_Refusal
			rerr: tape.Error
			buf, p, limit, rref, rerr = direct_put_rare_scalar(RAW_TIME, plan, vf, va, w, buf, p, limit, SLOP, grow, put_bool, put_i64, put_f64, put_rare, put_string_inline, put_string_sync)
			if rerr != nil || rref != .None {
				sync_cursor(w, buf, p)
				return rref, rerr
			}
		}
	}
}

@(private = "file", cold, require_results)
direct_unwrap_wrapper :: #force_no_inline proc "contextless" (plan: ^Plan, rec: ^Record, at: uintptr) -> (^Record, uintptr, bool, bool) {
	return unwrap_wrapper(plan, rec, at)
}

// Writes `s` inline or via `put_string_sync`; when `ENSURE_ROOM` is true, guarantees `uintptr(p) <= uintptr(limit)`
// even when `put_string_sync` encountered a sticky error so subsequent writes (colon/value) stay inside scratch.
@(private, require_results)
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
// Invariant: `uintptr(p) <= uintptr(limit)` reserves `>= slop` bytes for open/sep/element/close.
@(private = "file", require_results)
direct_put_prim_list :: #force_no_inline proc(
	$T: typeid, data: uintptr, n: int, stride: uintptr, depth: int, w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, Marshal_Refusal) #no_bounds_check {
	buf, p, limit := buf0, p0, limit0
	p, _ = open_container(p, false, u64(n), false)
	aux := u32(0)
	ea := data
	for _ in 0 ..< n {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = grow(w, buf, p, slop, slop)
			if has_err(w) {
				return buf, p, limit, .None
			}
		}
		grew: bool
		buf, p, limit, grew = put_sep(w, buf, p, limit, &aux, depth + 1)
		if grew && has_err(w) {
			return buf, p, limit, .None
		}
		when T == f64 {
			fok: bool
			if p, fok = put_f64(p, (^f64)(ea)^); !fok {
				return buf, p, limit, .No_Spelling
			}
		} else {
			p = put_i64(p, (^i64)(ea)^)
		}
		ea += stride
	}
	buf, p, limit = close_container(w, buf, p, limit, false, 1, depth)
	return buf, p, limit, .None
}

// Tight loop for `map[string]i64` and `map[string]string` (unsorted, lexicographic when `SORTED && !LEN_FIRST`,
// or length-first canonical CBOR order `(len(s), lex)` when `SORTED && LEN_FIRST`).
// Invariant: `size_of(string)` (16/8) and `size_of(i64)` (8) both divide Odin's `runtime.MAP_CACHE_LINE_SIZE` (64),
// so Odin map cells have zero inter-cell padding and `ks`/`vs` can be indexed directly as contiguous arrays.
@(private = "file", require_results)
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

	ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw, info)
	keys_arr, vals_i64, vals_str := ([^]string)(ks), ([^]i64)(vs), ([^]string)(vs)
	buf, p, limit := buf0, p0, limit0
	aux: u32
	when SORTED {
		inline_items: [64]Direct_Str_Sort_Item = ---
		items, heap_items, cerr := direct_collect_sorted_str_slots(LEN_FIRST, inline_items[:], keys_arr, hs, mlen, runtime.map_cap(raw), allocator)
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
		for i in 0 ..< runtime.map_cap(raw) {
			if !runtime.map_hash_is_valid(hs[i]) {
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
@(private = "file", cold, require_results)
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
	ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw, info)
	i := step
	for i < left && !runtime.map_hash_is_valid(hs[i]) {
		i += 1
	}
	if i >= left {
		buf, p, limit = close_container(w, buf, p, limit, true, aux, top - 1)
		return step, aux, buf, p, limit, nil, 0, .Closed
	}
	step = i + 1
	key := runtime.map_cell_index_dynamic(ks, info.ks, uintptr(i))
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
	return step, aux, buf, p, limit, element_of(rec), runtime.map_cell_index_dynamic(vs, info.vs, uintptr(i)), .Value
}

// Emits all remaining set bits of a `.Bit_Set` frame in one tight loop, then closes the sequence.
@(private = "file", cold, require_results)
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
@(private = "file", cold, require_results)
direct_put_rare_scalar :: #force_no_inline proc(
	$RAW_TIME: bool, plan: ^Plan, vf: ^Record, va: uintptr, w: ^$W, buf, p, limit: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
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
		np, ok := put_f64(p, (^f64)(va)^)
		if !ok {
			return buf, np, limit, .No_Spelling, nil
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
		np, ok := put_rare(p, {.F32, u64(transmute(u32)(^f32)(va)^), ""})
		if !ok {
			return buf, np, limit, .No_Spelling, nil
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
			np, pok := put_rare(p, {.Time, u64((^time.Time)(va)^._nsec), ""})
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
