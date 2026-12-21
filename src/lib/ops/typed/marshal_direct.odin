package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Format-agnostic direct marshaler specialized at compile time on format emitter callbacks.
// Keeps `Plan`, `Record`, and `Meta` private to `package typed` while allowing formats (JSON, CBOR, etc.)
// to emit wire bytes straight into their output buffer without runtime format branching or token-sequence
// buffering.

// Why `marshal_direct` refused a value (a subset of `write.Refusal` plus `None`, avoiding importing `lib/ops/write`).
Marshal_Refusal :: enum u8 {
	None,
	No_Spelling,
	Malformed,
}

// Key ordering mode for maps and structs in `marshal_direct`. `.Written` assumes string-keyed maps sort by
// `(len(s), s)` (matching RFC 8949 Deterministic CBOR text strings) and bypasses `$sort_key_less`.
Key_Order :: enum u8 {
	None,
	Text,
	Length_First,
	Written,
}

// Kind of a decoded map key handed to format callbacks.
@(private)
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
@(private)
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

@(private = "file")
Direct_Frame_Mode :: enum u16 {
	Root,
	Struct,
	List,
	Map,
	Bits,
	Sorted,
}

@(private)
Direct_Frame :: struct {
	r:        ^Record,
	at:       uintptr, // Struct/Map/Bits: value addr; List: next element addr; Sorted: saved `len(sorted_entries)`
	left:     int,     // List/Sorted/Struct(sorted): remaining/end count; Map/Bits: slot/bit cap
	step:     int,     // List: elem stride; Map/Bits/Sorted/Struct(sorted): cursor index
	aux:      u32,     // format-owned state (e.g. JSON lead/0-1)
	mode:     Direct_Frame_Mode,
	has_omit: bool,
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
//   uninterrupted inline write (open/close container, fast key, lead/indent, or leaf scalar). When
//   `USE_PREENCODED_KEYS` is true, `SLOP` must cover `close_container` tail + `put_sep` + `open_container` with no
//   intermediate `p > limit` grow check.
// - `buf_state(w, slop)`: returns `(buf, p, limit)` with `limit = buf + max(size - slop, 0)`.
// - `sync_cursor(w, buf, p)`: writes `ptr_sub(p, buf)` back to `w`'s cursor.
// - `grow(w, buf, p, need, slop)`: syncs cursor, reserves `>= need` writable bytes (on sticky error returns scratch
//   with `p <= limit`), and returns refreshed `(buf, p, limit)`.
// - `has_err(w)`: whether `w` recorded a sticky I/O or allocator error.
// - `put_string_inline(p, s)`: writes short clean `s` at `p` and returns bytes written (`> 0`), or `0` to delegate.
// - `put_string_sync(w, buf, p, limit, s, slop)`: syncs cursor, writes `s`, refreshes `(buf, p, limit)` (including on `!ok`,
//   never returning stale freed pointers), and returns `ok = false` on unspellable text (e.g. invalid UTF-8).
// - `put_sep`/`put_key_lead`: emit separator/lead (and optional pretty indent); return `grew = true` only if `grow`
//   or an out-of-line writer path ran so loops can break on sticky `has_err(w)` without checking on the inline path.
// - `put_null`, `put_bool`, `put_i64`, `put_f64`, `put_rare`, `open_container`, `put_key_after`: write inline at `p`
//   within `SLOP` bytes. `put_f64` and `put_rare` return `ok = false` on `.No_Spelling` (e.g. non-finite JSON float).
// - `USE_PREENCODED_KEYS`: when true, struct members with `r.key_size != 0` call `put_fast_key` with `plan.strings`
//   bytes (guaranteed non-`.End`, non-omittable, `>= 16` B readable pad); all other members call `put_member_key`.
// - `NEEDS_COUNT`: when true, containers compute exact non-omitted counts before `open_container` and skip frames
//   for empty containers.
// - `HAS_STRUCT_PREP`: when true, `prep_plan`/`unprep_plan` precompute format-owned struct key state (`PV`) and,
//   when `KEY_ORDER != .None`, per-struct sorted member index offsets returned by `struct_order_base(pv, struct_id)`
//   indexing into `sidx`. When false and `KEY_ORDER != .None`, struct blocks are sorted natively by name (`.Written`
//   and `.Length_First` sort by `(len(s), s)`).
// - `RAW_TIME`: compile-time flag. When true, `.Time` skips `format_time_utc` and hands
//   `Direct_Scalar{kind = .Time, raw = u64(t._nsec)}` directly to `put_rare`.
@(require_results)
marshal_direct :: proc(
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
	put_nonfinite: proc "contextless" (w: ^W, p: [^]u8, f: f64) -> ([^]u8, bool) = nil,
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
		sorted_first, serr = direct_build_sorted_structs(HAS_STRUCT_PREP, KEY_ORDER, &sstructs, plan, prep_view, struct_sidx, struct_order_base, allocator)
		if serr != nil {
			direct_sorted_structs_destroy(&sstructs)
			return .None, serr
		}
		defer direct_sorted_structs_destroy(&sstructs)
	} else {
		_ = struct_sidx
	}
	when USE_PREENCODED_KEYS {
		key_bytes := raw_data(plan.strings)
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
					buf, p, limit = put_fast_key(w, buf, p, limit, &cur.aux, top, key_bytes[uint(r.key_off):], ks)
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
							buf, p, limit = put_fast_key(w, buf, p, limit, &cur.aux, top, key_bytes[uint(r.key_off):], int(r.key_size))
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
				if cur.has_omit {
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
						cnt := count_struct_members(plan, first, up.at) if cur.has_omit else u64(plan.meta[up.r.meta].count)
						init_aux: u32
						p, init_aux = open_container(p, true, cnt, cnt == 0)
						elem_at := up.at
						up.at += uintptr(up.step)
						if cnt > 0 {
							cur.r, cur.at, cur.aux = first, elem_at, init_aux
							continue next
						}
					} else {
						init_aux: u32
						p, init_aux = open_container(p, true, 0, false)
						cur.r, cur.at, cur.aux = first, up.at, init_aux
						up.at += uintptr(up.step)
						continue next
					}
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
			f := (^f64)(va)^
			if p, ok = put_f64(p, f); !ok {
				if put_nonfinite != nil {
					if p, ok = put_nonfinite(w, p, f); ok {
						continue next
					}
				}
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
					cur = Direct_Frame{r = first, at = va, step = int(uintptr(first)), aux = init_aux, mode = .Struct, has_omit = has_omit}
				} else {
					cur = Direct_Frame{r = first, at = va, aux = init_aux, mode = .Struct, has_omit = has_omit}
				}
			case .Slice, .Dynamic, .Array:
				data, n := list_data_len(plan, vf, va)
				if n == 0 {
					p, _ = open_container(p, false, 0, true)
				} else {
					elem := element_of(vf)
					if elem.kind == .F64 || elem.kind == .I64 {
						bad_idx: int
						if elem.kind == .F64 {
							buf, p, limit, bad_idx = direct_put_prim_list(f64, data, n, uintptr(elem.stride), top, w, buf, p, limit, SLOP, grow, has_err, open_container, close_container, put_sep, put_i64, put_f64, put_nonfinite)
						} else {
							buf, p, limit, bad_idx = direct_put_prim_list(i64, data, n, uintptr(elem.stride), top, w, buf, p, limit, SLOP, grow, has_err, open_container, close_container, put_sep, put_i64, put_f64, put_nonfinite)
						}
						if bad_idx >= 0 || has_err(w) {
							sync_cursor(w, buf, p)
							return .No_Spelling if bad_idx >= 0 else .None, nil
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
				mlen := raw_map_len(raw)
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
						cur = Direct_Frame{r = vf, at = va, left = raw_map_cap(raw), step = 0, aux = init_aux, mode = .Map}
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
			buf, p, limit, rref, rerr = direct_put_rare_scalar(RAW_TIME, plan, vf, va, w, buf, p, limit, SLOP, grow, put_bool, put_i64, put_f64, put_rare, put_string_inline, put_string_sync, put_nonfinite)
			if rerr != nil || rref != .None {
				sync_cursor(w, buf, p)
				return rref, rerr
			}
		}
	}
}

// Counts non-omitted members of a struct block starting at `first`. Invariant: struct blocks terminate with `.End`.
@(private = "file", require_results)
count_struct_members :: #force_no_inline proc "contextless" (plan: ^Plan, first: ^Record, at: uintptr) -> u64 #no_bounds_check {
	n := u64(0)
	for r := first; r.kind != .End; r = intrinsics.ptr_offset(r, 1) {
		if !member_omitted(plan, r, at + uintptr(r.offset)) {
			n += 1
		}
	}
	return n
}

@(private = "file", cold, require_results)
direct_unwrap_wrapper :: #force_no_inline proc "contextless" (plan: ^Plan, rec: ^Record, at: uintptr) -> (^Record, uintptr, bool, bool) {
	return unwrap_wrapper(plan, rec, at)
}
