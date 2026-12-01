package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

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

// Cold scalar value handed to `$put_rare`: `raw` holds `u64`, `u64(transmute(u32)f32)`, or bit-pattern of `i64`/`u64`;
// `text` holds formatted UTC RFC 3339 for `.Time`.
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

@(private = "file")
Direct_Frame_Mode :: enum u16 {
	Root,
	Struct,
	List,
	Map,
	Bits,
	Sorted,
}

@(private = "file")
Direct_Frame_Flag :: enum u16 {
	Has_Omit,
}

@(private = "file")
Direct_Frame_Flags :: bit_set[Direct_Frame_Flag; u16]

@(private = "file")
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

@(private = "file")
Direct_Sort_Entry :: struct($K: typeid) {
	key: K,
	rec: ^Record,
	val: uintptr,
}

// Compact map-only sort entry used when `HAS_STRUCT_PREP` handles structs separately (every map entry shares `cur.r`).
@(private = "file")
Direct_Sort_Map_Entry :: struct($K: typeid) {
	key: K,
	val: uintptr,
}

@(private = "file")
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
// - `put_string_sync(w, buf, p, s, slop)`: syncs cursor, writes `s`, refreshes `(buf, p, limit)` (including on `!ok`,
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
//   indexing into `sidx`; otherwise sorted structs fall back to `sorted_entries`.
@(require_results)
marshal_direct :: proc(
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
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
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
	made: Plan
	plan := plan
	if plan, err = resolve_marshal_plan(value, T, tag_key, plan, &made, allocator, keys); err != nil {
		return .None, err
	}
	defer if plan == &made {
		plan_destroy(&made)
	}
	prep_view: PV
	when HAS_STRUCT_PREP {
		struct_sidx: [^]u32
		perr: runtime.Allocator_Error
		prep_view, struct_sidx, perr = prep_plan(w, plan, allocator)
		if perr != nil {
			unprep_plan(w)
			return .None, perr
		}
		defer unprep_plan(w)
		when SORT_KEYS {
			inline_sfirst: [DIRECT_INLINE_STRUCTS]^Record = ---
			inline_srecs: [DIRECT_INLINE_RECS]Record = ---
			sstructs := Direct_Sorted_Structs{
				first_inline = inline_sfirst[:],
				recs_inline  = inline_srecs[:],
			}
			sorted_first: [^]^Record
			sorted_first, perr = direct_build_sorted_structs(&sstructs, plan, prep_view, struct_sidx, struct_order_base, allocator)
			if perr != nil {
				direct_sorted_structs_destroy(&sstructs)
				return .None, perr
			}
			defer direct_sorted_structs_destroy(&sstructs)
		} else {
			_ = struct_sidx
		}
	}
	when USE_PREENCODED_KEYS && (!SORT_KEYS || HAS_STRUCT_PREP) {
		keys := raw_data(plan.strings)
	}
	inline_frames: [INLINE_FRAMES]Direct_Frame = ---
	frames := raw_data(inline_frames[:])
	top, cap_frames := 0, INLINE_FRAMES
	defer free_frames(frames, cap_frames, allocator)
	when SORT_KEYS {
		Sort_Entry :: Direct_Sort_Map_Entry(K) when HAS_STRUCT_PREP else Direct_Sort_Entry(K)
		sorted_entries: [dynamic]Sort_Entry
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
			when USE_PREENCODED_KEYS && (!SORT_KEYS || HAS_STRUCT_PREP) {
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
					first := (^Record)(uintptr(cur.step)) when (HAS_STRUCT_PREP && SORT_KEYS) else up.r.first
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
					cur.step, cur.aux, buf, p, limit, vf, va, res = direct_step_sorted(HAS_STRUCT_PREP, cur.r, cur.at, cur.left, cur.step, cur.aux, top, &sorted_entries, w, buf, p, limit, SLOP, grow, put_sort_key, close_container)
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
				when SORT_KEYS && !HAS_STRUCT_PREP {
					nf, opened, serr := direct_open_sorted_struct(plan, vf, va, &sorted_entries, allocator, make_sort_key, sort_key_less)
					if serr != nil {
						sync_cursor(w, buf, p)
						return .None, serr
					}
					if !opened {
						p, _ = open_container(p, true, 0, true)
					} else {
						if !push_frame(&frames, &top, &cap_frames, cur, allocator, &err) {
							sync_cursor(w, buf, p)
							return .None, err
						}
						init_aux: u32
						p, init_aux = open_container(p, true, u64(nf.left - nf.step), false)
						nf.aux = init_aux
						cur = nf
					}
				} else {
					has_omit := .Has_Omit in plan.meta[vf.meta].flags
					first := vf.first
					when HAS_STRUCT_PREP && SORT_KEYS {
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
					when HAS_STRUCT_PREP && SORT_KEYS {
						cur = Direct_Frame{r = first, at = va, step = int(uintptr(first)), aux = init_aux, mode = .Struct, flags = {.Has_Omit} if has_omit else {}}
					} else {
						cur = Direct_Frame{r = first, at = va, aux = init_aux, mode = .Struct, flags = {.Has_Omit} if has_omit else {}}
					}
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
					when SORT_KEYS {
						when KEY_ORDER == .Text {
							mm := &plan.meta[vf.meta]
							elem := element_of(vf)
							if mm.key_kind == .String && (elem.kind == .I64 || elem.kind == .String) {
								ok: bool
								merr: tape.Error
								buf, p, limit, ok, merr = direct_put_sorted_flat_string_map(mm.map_info, raw, mlen, elem.kind == .I64, top + 1, w, buf, p, limit, SLOP, allocator, grow, has_err, open_container, close_container, put_key_lead, put_key_after, put_i64, put_string_inline, put_string_sync)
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
						}
						nf, mref, merr := direct_open_sorted_map(HAS_STRUCT_PREP, KEY_ORDER, plan, vf, raw, &sorted_entries, allocator, make_sort_key, sort_key_less)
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
						mm := &plan.meta[vf.meta]
						elem := element_of(vf)
						if mm.key_kind == .String && (elem.kind == .I64 || elem.kind == .String) {
							ok: bool
							buf, p, limit, ok = direct_put_flat_string_map(mm.map_info, raw, mlen, elem.kind == .I64, top + 1, w, buf, p, limit, SLOP, grow, has_err, open_container, close_container, put_key_lead, put_key_after, put_i64, put_string_inline, put_string_sync)
							if !ok {
								sync_cursor(w, buf, p)
								return .No_Spelling, nil
							}
							if has_err(w) {
								sync_cursor(w, buf, p)
								return .None, nil
							}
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
			buf, p, limit, rref, rerr = direct_put_rare_scalar(plan, vf, va, w, buf, p, limit, SLOP, grow, put_bool, put_i64, put_f64, put_rare, put_string_inline, put_string_sync)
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
@(private = "file", require_results)
direct_put_str :: #force_inline proc(
	w: ^$W, buf, p, limit: [^]u8, s: string, slop: int, $ENSURE_ROOM: bool,
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if wrote := put_string_inline(p, s); wrote > 0 {
		return buf, p[wrote:], limit, true
	}
	nbuf, np, nlimit, ok := put_string_sync(w, buf, p, s, slop)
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

// Tight loop for unsorted `map[string]i64` and `map[string]string`.
// Invariant: `size_of(string)` (16/8) and `size_of(i64)` (8) both divide Odin's `runtime.MAP_CACHE_LINE_SIZE` (64),
// so Odin map cells have zero inter-cell padding and `ks`/`vs` can be indexed directly as contiguous arrays.
@(private = "file", require_results)
direct_put_flat_string_map :: #force_no_inline proc(
	info: ^runtime.Map_Info, raw: runtime.Raw_Map, mlen: int, is_i64: bool, depth: int, w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_key_lead: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_key_after: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw, info)
	keys_arr, vals_i64, vals_str := ([^]string)(ks), ([^]i64)(vs), ([^]string)(vs)
	buf, p, limit := buf0, p0, limit0
	aux: u32
	p, aux = open_container(p, true, u64(mlen), false)
	for i in 0 ..< runtime.map_cap(raw) {
		if !runtime.map_hash_is_valid(hs[i]) {
			continue
		}
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = grow(w, buf, p, slop, slop)
			if has_err(w) {
				return buf, p, limit, true
			}
		}
		grew: bool
		buf, p, limit, grew = put_key_lead(w, buf, p, limit, &aux, depth)
		if grew && has_err(w) {
			return buf, p, limit, true
		}
		ok: bool
		buf, p, limit, ok = direct_put_str(w, buf, p, limit, keys_arr[i], slop, true, put_string_inline, put_string_sync, grow)
		if !ok {
			return buf, p, limit, false
		}
		p = put_key_after(p)
		if is_i64 {
			p = put_i64(p, vals_i64[i])
		} else {
			buf, p, limit, ok = direct_put_str(w, buf, p, limit, vals_str[i], slop, false, put_string_inline, put_string_sync, grow)
			if !ok {
				return buf, p, limit, false
			}
		}
	}
	buf, p, limit = close_container(w, buf, p, limit, true, aux, depth - 1)
	return buf, p, limit, true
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
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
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
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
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

@(private = "file", require_results)
direct_step_sorted :: #force_inline proc(
	$MAP_ONLY: bool, frame_r: ^Record, at: uintptr, left, step0: int, aux0: u32, top: int, sorted_entries: ^[dynamic]$E, w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sort_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^$K) -> ([^]u8, [^]u8, [^]u8, bool),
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
	when MAP_ONLY {
		return step, aux, buf, p, limit, frame_r, e.val, .Value
	} else {
		_ = frame_r
		return step, aux, buf, p, limit, e.rec, e.val, .Value
	}
}

@(private = "file")
DIRECT_INLINE_STRUCTS :: 128
@(private = "file")
DIRECT_INLINE_RECS :: 64

// Precomputed per-struct sorted `Record` blocks (`first[struct_id]`). Structs already in sorted order point
// straight at `rec.first` in `plan.records`; only reordered structs copy their records + `.End` into `recs`.
@(private = "file")
Direct_Sorted_Structs :: struct {
	first_inline: []^Record,
	recs_inline:  []Record,
	first:        []^Record,
	first_heap:   bool,
	recs_dyn:     [dynamic]Record,
	allocator:    runtime.Allocator,
}

@(private = "file", require_results)
direct_build_sorted_structs :: #force_no_inline proc(
	ss: ^Direct_Sorted_Structs,
	plan: ^Plan,
	prep_view: $PV,
	struct_sidx: [^]u32,
	$struct_order_base: proc "contextless" (pv: PV, struct_id: u32) -> u32,
	allocator: runtime.Allocator,
) -> ([^]^Record, runtime.Allocator_Error) #no_bounds_check {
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
		base := int(struct_order_base(prep_view, struct_id))
		in_order := true
		for i in 0 ..< scount {
			if struct_sidx[base + i] != u32(i) {
				in_order = false
				break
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
		base := int(struct_order_base(prep_view, struct_id))
		dst := &recs[pos]
		for i in 0 ..< scount {
			recs[pos + i] = intrinsics.ptr_offset(rec.first, int(struct_sidx[base + i]))^
		}
		recs[pos + scount] = intrinsics.ptr_offset(rec.first, scount)^
		ss.first[struct_id] = dst
		pos += scount + 1
	}
	return raw_data(ss.first), nil
}

@(private = "file")
direct_sorted_structs_destroy :: proc(ss: ^Direct_Sorted_Structs) {
	if ss.first_heap {
		delete(ss.first, ss.allocator)
	}
	delete(ss.recs_dyn)
}

// Compact 16-byte string-map sort item: big-endian 8-byte key prefix plus map slot index.
@(private = "file")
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

@(private = "file")
direct_sort_str_items_intro :: #force_inline proc "contextless" (s: []Direct_Str_Sort_Item, keys: [^]string, next_off: int) #no_bounds_check {
	direct_introsort(s, Direct_Str_Sort_Ctx{keys, next_off}, direct_str_item_less)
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

// Sorts string-map items lexicographically: iterative prefix-word introsort for small maps, iterative LSD 8-bit
// radix sort skipping invariant prefix bytes for large maps (`>= DIRECT_STR_RADIX_MIN`), falling back to in-place
// introsort if scratch allocation fails.
@(private = "file")
direct_sort_str_items :: proc(items: []Direct_Str_Sort_Item, keys: [^]string, allocator: runtime.Allocator) #no_bounds_check {
	n := len(items)
	if n < DIRECT_STR_RADIX_MIN || allocator.procedure == nil {
		direct_sort_str_items_intro(items, keys, 8)
		return
	}
	tmp, aerr := make([]Direct_Str_Sort_Item, n, allocator)
	if aerr != nil || len(tmp) < n || raw_data(tmp) == nil {
		direct_sort_str_items_intro(items, keys, 8)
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
					if run_len >= DIRECT_STR_RADIX_MIN {
						if wp < len(work) {
							work[wp] = {lo = rng.lo + lo, hi = rng.lo + hi, depth = next_d}
							wp += 1
						} else {
							sub := seg[lo:hi]
							direct_radix_words(sub, tmp[rng.lo + lo:rng.lo + hi])
							for slo := 0; slo < run_len; {
								shi := slo + 1
								sw0 := sub[slo].word
								for shi < run_len && sub[shi].word == sw0 {
									shi += 1
								}
								if shi - slo > 1 {
									direct_sort_str_items_intro(sub[slo:shi], keys, next_d + 8)
								}
								slo = shi
							}
						}
					} else {
						direct_sort_str_items_intro(seg[lo:hi], keys, next_d + 8)
					}
				}
			}
			lo = hi
		}
	}
}

// Tight loop for lexicographically sorted `map[string]i64` and `map[string]string` (`KEY_ORDER == .Text`).
// Uses a 64-entry stack buffer for small maps and skips `.Sorted` frame push/pop.
@(private = "file", require_results)
direct_put_sorted_flat_string_map :: #force_no_inline proc(
	info: ^runtime.Map_Info, raw: runtime.Raw_Map, mlen: int, is_i64: bool, depth: int, w: ^$W, buf0, p0, limit0: [^]u8, slop: int, allocator: runtime.Allocator,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_key_lead: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_key_after: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, bool, tape.Error) #no_bounds_check {
	buf, p, limit := buf0, p0, limit0
	inline_items: [64]Direct_Str_Sort_Item = ---
	items: []Direct_Str_Sort_Item
	heap_items: []Direct_Str_Sort_Item
	if mlen <= len(inline_items) {
		items = inline_items[:mlen]
	} else {
		if allocator.procedure == nil {
			return buf, p, limit, true, .Out_Of_Memory
		}
		aerr: runtime.Allocator_Error
		heap_items, aerr = make([]Direct_Str_Sort_Item, mlen, allocator)
		if aerr != nil || len(heap_items) < mlen || raw_data(heap_items) == nil {
			return buf, p, limit, true, aerr if aerr != nil else .Out_Of_Memory
		}
		items = heap_items
	}
	defer if len(heap_items) > 0 {
		delete(heap_items, allocator)
	}
	ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw, info)
	keys_arr, vals_i64, vals_str := ([^]string)(ks), ([^]i64)(vs), ([^]string)(vs)
	count := 0
	for slot in 0 ..< runtime.map_cap(raw) {
		if !runtime.map_hash_is_valid(hs[slot]) {
			continue
		}
		items[count] = {word = direct_key_word(keys_arr[slot], 0), slot = u64(slot)}
		count += 1
	}
	if count == 0 {
		p, _ = open_container(p, true, 0, true)
		return buf, p, limit, true, nil
	}
	direct_sort_str_items(items[:count], keys_arr, allocator)
	aux: u32
	p, aux = open_container(p, true, u64(count), false)
	for it in items[:count] {
		slot := int(it.slot)
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = grow(w, buf, p, slop, slop)
			if has_err(w) {
				return buf, p, limit, true, nil
			}
		}
		grew: bool
		buf, p, limit, grew = put_key_lead(w, buf, p, limit, &aux, depth)
		if grew && has_err(w) {
			return buf, p, limit, true, nil
		}
		ok: bool
		buf, p, limit, ok = direct_put_str(w, buf, p, limit, keys_arr[slot], slop, true, put_string_inline, put_string_sync, grow)
		if !ok {
			return buf, p, limit, false, nil
		}
		p = put_key_after(p)
		if is_i64 {
			p = put_i64(p, vals_i64[slot])
		} else {
			buf, p, limit, ok = direct_put_str(w, buf, p, limit, vals_str[slot], slop, false, put_string_inline, put_string_sync, grow)
			if !ok {
				return buf, p, limit, false, nil
			}
		}
	}
	buf, p, limit = close_container(w, buf, p, limit, true, aux, depth - 1)
	return buf, p, limit, true, nil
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
direct_sort_entries :: #force_inline proc "contextless" (s: []$E, $sort_key_less: proc "contextless" (a, b: ^$K) -> bool) #no_bounds_check {
	entry_less :: #force_inline proc "contextless" (_: struct{}, a, b: ^E) -> bool #no_bounds_check {
		return sort_key_less(&a.key, &b.key)
	}
	direct_introsort(s, struct{}{}, entry_less)
}

@(private = "file", cold, require_results)
direct_open_sorted_struct :: #force_no_inline proc(
	plan: ^Plan, vf: ^Record, va: uintptr, sorted_entries: ^[dynamic]Direct_Sort_Entry($K), allocator: runtime.Allocator,
	$make_sort_key: proc "contextless" (dk: Direct_Key) -> (K, bool),
	$sort_key_less: proc "contextless" (a, b: ^K) -> bool,
) -> (nf: Direct_Frame, non_empty: bool, err: tape.Error) #no_bounds_check {
	old_len := len(sorted_entries^)
	block := ([^]Record)(vf.first)
	for j in 0 ..< int(plan.meta[vf.meta].count) {
		member := &block[j]
		m_at := va + uintptr(member.offset)
		if member_omitted(plan, member, m_at) {
			continue
		}
		if allocator.procedure == nil {
			resize(sorted_entries, old_len)
			return {}, false, .Out_Of_Memory
		}
		key, _ := make_sort_key({.Text, plan.meta[member.meta].name, 0})
		if added, aerr := append(sorted_entries, Direct_Sort_Entry(K){key = key, rec = member, val = m_at}); aerr != nil || added == 0 {
			resize(sorted_entries, old_len)
			return {}, false, aerr if aerr != nil else .Out_Of_Memory
		}
	}
	if len(sorted_entries^) == old_len {
		return {}, false, nil
	}
	direct_sort_entries(sorted_entries[old_len:], sort_key_less)
	return Direct_Frame{at = uintptr(old_len), left = len(sorted_entries^), step = old_len, mode = .Sorted}, true, nil
}

@(private = "file", require_results)
direct_open_sorted_map :: #force_no_inline proc(
	$MAP_ONLY: bool, $KEY_ORDER: Key_Order, plan: ^Plan, vf: ^Record, raw: runtime.Raw_Map, sorted_entries: ^[dynamic]$E, allocator: runtime.Allocator,
	$make_sort_key: proc "contextless" (dk: Direct_Key) -> ($K, bool),
	$sort_key_less: proc "contextless" (a, b: ^K) -> bool,
) -> (nf: Direct_Frame, refusal: Marshal_Refusal, err: tape.Error) #no_bounds_check {
	mm := &plan.meta[vf.meta]
	info := mm.map_info
	ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw, info)
	val_rec := element_of(vf)
	mlen := runtime.map_len(raw)
	old_len := len(sorted_entries^)
	need := old_len + mlen
	mcap := runtime.map_cap(raw)
	when KEY_ORDER == .Text {
		if mm.key_kind == .String {
			inline_items: [256]Direct_Str_Sort_Item = ---
			items: []Direct_Str_Sort_Item
			heap_items: []Direct_Str_Sort_Item
			if mlen <= len(inline_items) {
				items = inline_items[:mlen]
			} else {
				if allocator.procedure == nil {
					return {}, .None, .Out_Of_Memory
				}
				aerr: runtime.Allocator_Error
				heap_items, aerr = make([]Direct_Str_Sort_Item, mlen, allocator)
				if aerr != nil || len(heap_items) < mlen || raw_data(heap_items) == nil {
					return {}, .None, aerr if aerr != nil else .Out_Of_Memory
				}
				items = heap_items
			}
			defer if len(heap_items) > 0 {
				delete(heap_items, allocator)
			}
			if need > cap(sorted_entries^) && allocator.procedure == nil {
				return {}, .None, .Out_Of_Memory
			}
			if aerr := non_zero_resize(sorted_entries, need); aerr != nil || len(sorted_entries^) < need || raw_data(sorted_entries^) == nil {
				return {}, .None, aerr if aerr != nil else .Out_Of_Memory
			}
			keys_arr := ([^]string)(ks)
			count := 0
			for slot in 0 ..< mcap {
				if !runtime.map_hash_is_valid(hs[slot]) {
					continue
				}
				items[count] = {word = direct_key_word(keys_arr[slot], 0), slot = u64(slot)}
				count += 1
			}
			direct_sort_str_items(items[:count], keys_arr, allocator)
			dst := sorted_entries[old_len:need]
			for it, idx in items[:count] {
				slot := int(it.slot)
				key, kok := make_sort_key({.Text, keys_arr[slot], 0})
				if !kok {
					non_zero_resize(sorted_entries, old_len)
					return {}, .No_Spelling, nil
				}
				vptr := runtime.map_cell_index_dynamic(vs, info.vs, uintptr(slot))
				when MAP_ONLY {
					dst[idx] = {key = key, val = vptr}
				} else {
					dst[idx] = {key = key, rec = val_rec, val = vptr}
				}
			}
			if count != mlen {
				non_zero_resize(sorted_entries, old_len + count)
			}
			return Direct_Frame{r = val_rec, at = uintptr(old_len), left = old_len + count, step = old_len, mode = .Sorted}, .None, nil
		}
	}
	if need > cap(sorted_entries^) && allocator.procedure == nil {
		return {}, .None, .Out_Of_Memory
	}
	if aerr := non_zero_resize(sorted_entries, need); aerr != nil || len(sorted_entries^) < need || raw_data(sorted_entries^) == nil {
		return {}, .None, aerr if aerr != nil else .Out_Of_Memory
	}
	dst := sorted_entries[old_len:need]
	count := 0
	if mm.key_kind == .String {
		keys_arr := ([^]string)(ks)
		for slot in 0 ..< mcap {
			if !runtime.map_hash_is_valid(hs[slot]) {
				continue
			}
			key, kok := make_sort_key({.Text, keys_arr[slot], 0})
			if !kok {
				non_zero_resize(sorted_entries, old_len)
				return {}, .No_Spelling, nil
			}
			vptr := runtime.map_cell_index_dynamic(vs, info.vs, uintptr(slot))
			when MAP_ONLY {
				dst[count] = {key = key, val = vptr}
			} else {
				dst[count] = {key = key, rec = val_rec, val = vptr}
			}
			count += 1
		}
	} else {
		for slot in 0 ..< mcap {
			if !runtime.map_hash_is_valid(hs[slot]) {
				continue
			}
			kptr := runtime.map_cell_index_dynamic(ks, info.ks, uintptr(slot))
			vptr := runtime.map_cell_index_dynamic(vs, info.vs, uintptr(slot))
			key, kok := make_sort_key(decode_map_key(plan, mm, kptr))
			if !kok {
				non_zero_resize(sorted_entries, old_len)
				return {}, .No_Spelling, nil
			}
			when MAP_ONLY {
				dst[count] = {key = key, val = vptr}
			} else {
				dst[count] = {key = key, rec = val_rec, val = vptr}
			}
			count += 1
		}
	}
	if count != mlen {
		non_zero_resize(sorted_entries, old_len + count)
	}
	direct_sort_entries(sorted_entries[old_len:old_len + count], sort_key_less)
	return Direct_Frame{r = val_rec, at = uintptr(old_len), left = old_len + count, step = old_len, mode = .Sorted}, .None, nil
}

// Writes a non-string map key (integer or enum). Routes `.Text` enum keys through `direct_put_str(..., ENSURE_ROOM = true)`
// so subsequent colon/value writes remain in scratch even if `put_string_sync` tripped a sticky `out.err`.
@(private = "file", cold, require_results)
direct_put_non_string_key :: proc(
	plan: ^Plan, m: ^Meta, key: uintptr, w: ^$W, buf, p, limit: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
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
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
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
	plan: ^Plan, vf: ^Record, va: uintptr, w: ^$W, buf, p, limit: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, v: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_rare: proc "contextless" (p: [^]u8, s: Direct_Scalar) -> ([^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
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
	case .Raw:
		return buf, p, limit, .None, tape.Bad_Option{"raw"}
	case:
		return buf, p, limit, .None, tape.Bad_Option{"type"}
	}
	return buf, p, limit, .None, nil
}
