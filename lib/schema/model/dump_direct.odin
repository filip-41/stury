// Format-agnostic direct model dumper specialized at compile time on format emitter callbacks.
// Walks a compiled `Type_Plan` with register-cached `(buf, p, limit)`, zero-allocation fast entry
// when omit/redact/capture/check are inactive, inline frame stack, and lazy scratch allocation.
package model

import "base:intrinsics"
import "base:runtime"
import "core:encoding/uuid"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"

@(private = "file", rodata)
DUMP_HEX_DIGITS := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'}

@(private = "file")
DUMP_INLINE_FRAMES :: 32

@(private = "file")
Dump_Frame_Mode :: enum u8 {
	Root,
	Struct,
	List,
	Map,
	Capture_Map,
}

@(private = "file")
Dump_Frame_Flag :: enum u8 {
	Check_Omit,
	Check_Secret,
}

@(private = "file")
Dump_Frame_Flags :: bit_set[Dump_Frame_Flag; u8]

@(private = "file")
Dump_Frame :: struct {
	at:        uintptr,
	si:        ^Struct_Info,
	using _:   struct #raw_union {
		df:  ^Dump_Field,
		idx: int,
	},
	count:     int,
	node_idx:  i32,
	stride:    u32,
	aux:       u32,
	mode:      Dump_Frame_Mode,
	flags:     Dump_Frame_Flags,
	elem_kind: Type_Kind,
	rel_count: u8,
}
when size_of(uintptr) == 8 {
	#assert(size_of(Dump_Frame) == 48)
}

// Lazily allocated working memory for cold dump features (maps, capture, custom carriers,
// `rules.Value`, long base64/hex, and `exclude_defaults`). Never allocated on the hot path.
@(private = "file")
Dump_Scratch :: struct {
	arena:      mem.Dynamic_Arena,
	vals:       runtime.Arena,
	omit:       Dump_Omit,
	releases:   [dynamic]runtime.Arena_Temp,
	allocator:  runtime.Allocator,
	vals_ready: bool,
}

// Format-agnostic direct model dumper. Walks `v` described by `mv` and emits wire bytes via compile-time
// `$` emitter callbacks matching `typed.marshal_direct`'s buffer contract. Returns `true` on success;
// on failure writes the error to `err_out^` and returns `false` (avoiding 88-byte `Error` copies on the hot path).
@(require_results)
dump_direct_raw :: #force_inline proc(
	mv: Model_View,
	v: rawptr,
	opts: Dump_Opts,
	sink: ^Sink,
	allocator: runtime.Allocator,
	w: ^$W,
	err_out: ^Error,
	$SLOP: int,
	$USE_PREENCODED_KEYS: bool,
	$SPLIT_FAST: bool,
	$buf_state: proc "contextless" (w: ^W, slop: int) -> (buf, p, limit: [^]u8),
	$sync_cursor: proc "contextless" (w: ^W, buf, p: [^]u8),
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> (new_buf, new_p, new_limit: [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, val: i64) -> [^]u8,
	$put_u64: proc "contextless" (p: [^]u8, val: u64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_f32: proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool),
	$put_raw_number: proc(w: ^W, buf, p, limit: [^]u8, text: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> bool {
	plan := mv.plan
	if intrinsics.expect(plan == nil || v == nil || len(plan.nodes) == 0, false) {
		err_out^ = Model_Error{kind = .Bad_Option, want = {text = "value"}}
		return false
	}
	if intrinsics.expect(opts.check, false) {
		if cerr := dump_check_cold(plan, mv.judging, v, opts, sink, allocator); cerr != nil {
			err_out^ = cerr
			return false
		}
	}
	when SPLIT_FAST {
		need_omit := plan.has_dump_omit || (plan.has_optional && (opts.exclude_none || opts.exclude_unset || opts.exclude_defaults))
		need_secret := opts.redact && plan.has_secrets
		need_paths := len(opts.redact_paths) > 0
		if !need_omit && !need_secret && !need_paths && !plan.has_capture {
			return dump_direct_loop(
				plan, v, opts, sink, allocator, w, err_out,
				SLOP, USE_PREENCODED_KEYS, false,
				buf_state, sync_cursor, grow, has_err,
				put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
				put_string_inline, put_string_sync,
				open_container, close_container, put_sep, put_fast_key, put_member_key,
			)
		}
	}
	return dump_direct_loop_features(
		plan, v, opts, sink, allocator, w, err_out,
		SLOP, USE_PREENCODED_KEYS,
		buf_state, sync_cursor, grow, has_err,
		put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_fast_key, put_member_key,
	)
}

@(private = "file", cold, require_results)
dump_direct_loop_features :: #force_no_inline proc(
	plan: ^Type_Plan,
	v: rawptr,
	opts: Dump_Opts,
	sink: ^Sink,
	allocator: runtime.Allocator,
	w: ^$W,
	err_out: ^Error,
	$SLOP: int,
	$USE_PREENCODED_KEYS: bool,
	$buf_state: proc "contextless" (w: ^W, slop: int) -> (buf, p, limit: [^]u8),
	$sync_cursor: proc "contextless" (w: ^W, buf, p: [^]u8),
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> (new_buf, new_p, new_limit: [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, val: i64) -> [^]u8,
	$put_u64: proc "contextless" (p: [^]u8, val: u64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_f32: proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool),
	$put_raw_number: proc(w: ^W, buf, p, limit: [^]u8, text: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> bool {
	return dump_direct_loop(
		plan, v, opts, sink, allocator, w, err_out,
		SLOP, USE_PREENCODED_KEYS, true,
		buf_state, sync_cursor, grow, has_err,
		put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_fast_key, put_member_key,
	)
}

@(private = "file", cold, require_results)
dump_check_cold :: #force_no_inline proc(plan: ^Type_Plan, judging: ^Applied, v: rawptr, opts: Dump_Opts, sink: ^Sink, allocator: runtime.Allocator) -> Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator, block_size = 16 * 1024)
	defer mem.dynamic_arena_destroy(&arena)
	scr := mem.dynamic_arena_allocator(&arena)
	omit_state := Dump_Omit{plan = plan, opts = opts, scratch = scr}
	defer dump_omit_destroy(&omit_state)
	omit_hook := Omit_Hook{fn = dump_field_omitted, ctx = &omit_state}
	return dump_check_with_omit(plan, judging, v, sink, &omit_hook, opts.validators, allocator, scr)
}

// Hot direct dump loop. Keeps `cur` in registers (never takes `&cur` on the hot path) and
// enters root structs directly at `top = 0` without pushing a `.Root` frame.
@(private = "file", require_results)
dump_direct_loop :: #force_inline proc(
	plan: ^Type_Plan,
	v: rawptr,
	opts: Dump_Opts,
	sink: ^Sink,
	allocator: runtime.Allocator,
	w: ^$W,
	err_out: ^Error,
	$SLOP: int,
	$USE_PREENCODED_KEYS: bool,
	$HAS_FEATURES: bool,
	$buf_state: proc "contextless" (w: ^W, slop: int) -> (buf, p, limit: [^]u8),
	$sync_cursor: proc "contextless" (w: ^W, buf, p: [^]u8),
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> (new_buf, new_p, new_limit: [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, val: i64) -> [^]u8,
	$put_u64: proc "contextless" (p: [^]u8, val: u64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_f32: proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool),
	$put_raw_number: proc(w: ^W, buf, p, limit: [^]u8, text: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> bool #no_bounds_check {
	when USE_PREENCODED_KEYS {
		keys := raw_data(plan.quoted_keys)
	}
	when HAS_FEATURES {
		redact_mask := resolve_redact_mask(opts.redact_mask)
		has_redact_paths := len(opts.redact_paths) > 0
		exclude_opt := opts.exclude_none || opts.exclude_unset || opts.exclude_defaults
	}
	inline_frames: [DUMP_INLINE_FRAMES]Dump_Frame = ---
	frames := raw_data(inline_frames[:])
	top, cap_frames := 0, DUMP_INLINE_FRAMES
	defer dump_free_frames(frames, cap_frames, allocator)

	scr: ^Dump_Scratch = nil
	defer if scr != nil {
		dump_scratch_destroy(scr)
	}

	nodes := raw_data(plan.nodes)
	structs := raw_data(plan.structs)
	buf, p, limit := buf_state(w, SLOP)

	root_tn := &nodes[plan.root]
	cur: Dump_Frame
	if intrinsics.expect(root_tn.kind == .Struct, true) {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = grow(w, buf, p, SLOP, SLOP)
			if has_err(w) {
				sync_cursor(w, buf, p)
				return true
			}
		}
		si := &structs[root_tn.struct_idx]
		init_aux: u32
		p, init_aux = open_container(p, true, false)
		sflags: Dump_Frame_Flags
		when HAS_FEATURES {
			if si.has_dump_omit || (si.has_optional && exclude_opt) {
				sflags += {.Check_Omit}
			}
			if opts.redact && si.has_secret {
				sflags += {.Check_Secret}
			}
		}
		cur = Dump_Frame{
			at    = uintptr(v),
			si    = si,
			df    = raw_data(si.dump_fields),
			aux   = init_aux,
			mode  = .Struct,
			flags = sflags,
		}
	} else {
		cur = Dump_Frame{
			at        = uintptr(v),
			count     = 1,
			node_idx  = plan.root,
			mode      = .Root,
			elem_kind = root_tn.kind,
		}
	}

	next: for {
		vf_kind := Type_Kind.Invalid
		vf_node := i32(-1)
		va := uintptr(0)
		pop_cur := false

		if cur.mode == .Struct {
			when !HAS_FEATURES {
				when USE_PREENCODED_KEYS {
					df := cur.df
					ks := int(df.key_size)
					if ks != 0 {
						cur.df = intrinsics.ptr_offset(df, 1)
						if uintptr(p) > uintptr(limit) {
							buf, p, limit = grow(w, buf, p, SLOP, SLOP)
							if has_err(w) {
								sync_cursor(w, buf, p)
								return true
							}
						}
						buf, p, limit = put_fast_key(w, buf, p, limit, &cur.aux, top + 1, keys[uint(df.key_off):], ks)
						vf_kind, vf_node, va = df.kind, df.node, cur.at + uintptr(df.offset)
					} else if df.kind != .Invalid {
						cur.df = intrinsics.ptr_offset(df, 1)
						if uintptr(p) > uintptr(limit) {
							buf, p, limit = grow(w, buf, p, SLOP, SLOP)
							if has_err(w) {
								sync_cursor(w, buf, p)
								return true
							}
						}
						ok: bool
						buf, p, limit, ok = put_member_key(w, buf, p, limit, &cur.aux, top + 1, cur.si.fields[df.field_idx].name)
						if !ok {
							sync_cursor(w, buf, p)
							err_out^ = dump_no_spelling()
							return false
						}
						vf_kind, vf_node, va = df.kind, df.node, cur.at + uintptr(df.offset)
					}
				} else {
					df := cur.df
					if df.kind != .Invalid {
						cur.df = intrinsics.ptr_offset(df, 1)
						if uintptr(p) > uintptr(limit) {
							buf, p, limit = grow(w, buf, p, SLOP, SLOP)
							if has_err(w) {
								sync_cursor(w, buf, p)
								return true
							}
						}
						ok: bool
						buf, p, limit, ok = put_member_key(w, buf, p, limit, &cur.aux, top + 1, cur.si.fields[df.field_idx].name)
						if !ok {
							sync_cursor(w, buf, p)
							err_out^ = dump_no_spelling()
							return false
						}
						vf_kind, vf_node, va = df.kind, df.node, cur.at + uintptr(df.offset)
					}
				}
			} else {
				for {
					df := cur.df
					if df.kind == .Invalid {
						break
					}
					cur.df = intrinsics.ptr_offset(df, 1)
					if .Check_Omit in cur.flags && dump_field_omitted_fast(plan, cur.si, df, rawptr(cur.at), opts, &scr, allocator) {
						continue
					}
					if uintptr(p) > uintptr(limit) {
						buf, p, limit = grow(w, buf, p, SLOP, SLOP)
						if has_err(w) {
							sync_cursor(w, buf, p)
							return true
						}
					}
					when USE_PREENCODED_KEYS {
						ks := int(df.key_size)
						if ks != 0 {
							buf, p, limit = put_fast_key(w, buf, p, limit, &cur.aux, top + 1, keys[uint(df.key_off):], ks)
						} else {
							ok: bool
							buf, p, limit, ok = put_member_key(w, buf, p, limit, &cur.aux, top + 1, cur.si.fields[df.field_idx].name)
							if !ok {
								sync_cursor(w, buf, p)
								err_out^ = dump_no_spelling()
								return false
							}
						}
					} else {
						ok: bool
						buf, p, limit, ok = put_member_key(w, buf, p, limit, &cur.aux, top + 1, cur.si.fields[df.field_idx].name)
						if !ok {
							sync_cursor(w, buf, p)
							err_out^ = dump_no_spelling()
							return false
						}
					}
					if (.Check_Secret in cur.flags && .Secret in df.flags) ||
					   (has_redact_paths && dump_redact_match(frames[:top], cur, opts.redact_paths)) {
						if wrote := put_string_inline(p, redact_mask); wrote > 0 {
							p = p[wrote:]
						} else {
							ok: bool
							buf, p, limit, ok = put_string_sync(w, buf, p, limit, redact_mask, SLOP)
							if !ok {
								sync_cursor(w, buf, p)
								err_out^ = dump_no_spelling()
								return false
							}
						}
						continue
					}
					vf_kind, vf_node, va = df.kind, df.node, cur.at + uintptr(df.offset)
					break
				}
			}

			if vf_kind == .Invalid {
				when HAS_FEATURES {
					if cur.si.capture_idx >= 0 {
						cap_rm := (^runtime.Raw_Map)(cur.at + cur.si.capture_offset)
						if cap_rm.len > 0 {
							cap_entries, cerr := dump_open_map_entries(&scr, plan, &nodes[cur.si.capture_node], rawptr(cur.at + cur.si.capture_offset), opts, allocator)
							if cerr != nil {
								sync_cursor(w, buf, p)
								err_out^ = cerr
								return false
							}
							if len(cap_entries) > 0 {
								cap_child := nodes[cur.si.capture_node].child
								cur.mode = .Capture_Map
								cur.at = uintptr(raw_data(cap_entries))
								cur.idx = 0
								cur.count = len(cap_entries)
								cur.node_idx = cap_child
								cur.elem_kind = nodes[cap_child].kind
								cur.rel_count += 1
								continue next
							}
						}
					}
				}
				buf, p, limit = close_container(w, buf, p, limit, true, cur.aux, top)
				// Reuse this struct frame for the next element of a list of structs without pop/push.
				can_reuse := true when !HAS_FEATURES else !has_redact_paths
				if can_reuse && top > 0 && cur.rel_count == 0 {
					up := &frames[top - 1]
					if up.mode == .List && up.idx < up.count && up.elem_kind == .Struct && !has_err(w) {
						up.idx += 1
						aux_one := u32(1)
						buf, p, limit, _ = put_sep(w, buf, p, limit, &aux_one, top)
						init_aux: u32
						p, init_aux = open_container(p, true, false)
						cur.at = up.at
						cur.df = raw_data(cur.si.dump_fields)
						cur.aux = init_aux
						up.at += uintptr(up.stride)
						continue next
					}
				}
				pop_cur = true
			}
		} else if cur.mode == .List {
			if cur.idx >= cur.count {
				buf, p, limit = close_container(w, buf, p, limit, false, 1, top)
				pop_cur = true
			} else {
				cur.idx += 1
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = grow(w, buf, p, SLOP, SLOP)
					if has_err(w) {
						sync_cursor(w, buf, p)
						return true
					}
				}
				buf, p, limit, _ = put_sep(w, buf, p, limit, &cur.aux, top + 1)
				va = cur.at
				cur.at += uintptr(cur.stride)
				when HAS_FEATURES {
					if has_redact_paths && dump_redact_match(frames[:top], cur, opts.redact_paths) {
						if wrote := put_string_inline(p, redact_mask); wrote > 0 {
							p = p[wrote:]
						} else {
							ok: bool
							buf, p, limit, ok = put_string_sync(w, buf, p, limit, redact_mask, SLOP)
							if !ok {
								sync_cursor(w, buf, p)
								err_out^ = dump_no_spelling()
								return false
							}
						}
						continue next
					}
				}
				vf_kind, vf_node = cur.elem_kind, cur.node_idx
			}
		} else {
			#partial switch cur.mode {
			case .Root:
				if cur.count == 0 {
					sync_cursor(w, buf, p)
					return true
				}
				cur.count = 0
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = grow(w, buf, p, SLOP, SLOP)
					if has_err(w) {
						sync_cursor(w, buf, p)
						return true
					}
				}
				vf_kind, vf_node, va = cur.elem_kind, cur.node_idx, cur.at
			case .Map, .Capture_Map:
				if cur.idx >= cur.count {
					buf, p, limit = close_container(w, buf, p, limit, true, cur.aux, top)
					pop_cur = true
				} else {
					entries := ([^]Sorted_Map_Entry)(cur.at)
					e := entries[cur.idx]
					cur.idx += 1
					when HAS_FEATURES {
						if cur.mode == .Capture_Map && struct_find_field(cur.si, e.key_text) >= 0 {
							sync_cursor(w, buf, p)
							err_out^ = dump_fail(frames[:top], cur, false, {}, sink, allocator, .Duplicate_Key)
							return false
						}
					}
					if uintptr(p) > uintptr(limit) {
						buf, p, limit = grow(w, buf, p, SLOP, SLOP)
						if has_err(w) {
							sync_cursor(w, buf, p)
							return true
						}
					}
					ok: bool
					buf, p, limit, ok = put_member_key(w, buf, p, limit, &cur.aux, top + 1, e.key_text)
					if !ok {
						sync_cursor(w, buf, p)
						err_out^ = dump_no_spelling()
						return false
					}
					when HAS_FEATURES {
						if has_redact_paths && dump_redact_match(frames[:top], cur, opts.redact_paths) {
							if wrote := put_string_inline(p, redact_mask); wrote > 0 {
								p = p[wrote:]
							} else {
								rok: bool
								buf, p, limit, rok = put_string_sync(w, buf, p, limit, redact_mask, SLOP)
								if !rok {
									sync_cursor(w, buf, p)
									err_out^ = dump_no_spelling()
									return false
								}
							}
							continue next
						}
					}
					vf_kind, vf_node, va = cur.elem_kind, cur.node_idx, uintptr(e.val_ptr)
				}
			}
		}

		if pop_cur {
			if cur.rel_count > 0 {
				dump_release_temps(scr, int(cur.rel_count))
			}
			if top == 0 {
				sync_cursor(w, buf, p)
				return true
			}
			top -= 1
			cur = frames[top]
			if has_err(w) {
				sync_cursor(w, buf, p)
				return true
			}
			continue next
		}

		// Hot scalar dispatch before wrapper unwrap so LLVM keeps leaf paths tight.
		if vf_kind == .String {
			s := (^string)(va)^
			if wrote := put_string_inline(p, s); wrote > 0 {
				p = p[wrote:]
				continue next
			}
			ok: bool
			buf, p, limit, ok = put_string_sync(w, buf, p, limit, s, SLOP)
			if !ok {
				sync_cursor(w, buf, p)
				err_out^ = dump_no_spelling()
				return false
			}
			continue next
		}
		if vf_kind == .I64 {
			p = put_i64(p, (^i64)(va)^)
			continue next
		}
		if vf_kind == .F64 {
			ok: bool
			if p, ok = put_f64(p, (^f64)(va)^); !ok {
				sync_cursor(w, buf, p)
				err_out^ = dump_fail(frames[:top], cur, false, {}, sink, allocator, .Non_Finite)
				return false
			}
			continue next
		}
		if vf_kind == .Bool {
			p = put_bool(p, (^bool)(va)^)
			continue next
		}

		#partial switch vf_kind {
		case .I32:
			p = put_i64(p, i64((^i32)(va)^))
			continue next
		case .U64:
			p = put_u64(p, (^u64)(va)^)
			continue next
		case .U32:
			p = put_u64(p, u64((^u32)(va)^))
			continue next
		case .F32:
			ok: bool
			if p, ok = put_f32(p, (^f32)(va)^); !ok {
				sync_cursor(w, buf, p)
				err_out^ = dump_fail(frames[:top], cur, false, {}, sink, allocator, .Non_Finite)
				return false
			}
			continue next
		case .I8:
			p = put_i64(p, i64((^i8)(va)^))
			continue next
		case .I16:
			p = put_i64(p, i64((^i16)(va)^))
			continue next
		case .U8:
			p = put_u64(p, u64((^u8)(va)^))
			continue next
		case .U16:
			p = put_u64(p, u64((^u16)(va)^))
			continue next
		case .Struct:
			if cur.mode != .Root {
				if top + 1 >= tape.DEFAULT_DEPTH {
					sync_cursor(w, buf, p)
					err_out^ = tape.Error(tape.Exceeded{kind = .Depth})
					return false
				}
				if !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
					sync_cursor(w, buf, p)
					err_out^ = runtime.Allocator_Error.Out_Of_Memory
					return false
				}
			}
			si := &structs[nodes[vf_node].struct_idx]
			init_aux: u32
			p, init_aux = open_container(p, true, false)
			sflags: Dump_Frame_Flags
			when HAS_FEATURES {
				if si.has_dump_omit || (si.has_optional && exclude_opt) {
					sflags += {.Check_Omit}
				}
				if opts.redact && si.has_secret {
					sflags += {.Check_Secret}
				}
			}
			cur = Dump_Frame{
				at    = va,
				si    = si,
				df    = raw_data(si.dump_fields),
				aux   = init_aux,
				mode  = .Struct,
				flags = sflags,
			}
			continue next
		}

		// Cold path: unwrap wrappers (`.Maybe`, `.Ptr`, `.Union`, `.Custom`), then emit containers or rare scalars.
		cur_depth := 0 if cur.mode == .Root else top + 1
		pending_tag: ^Union_Info = nil
		pending_arm: u32 = 0
		pending_rels: u8 = 0
		if vf_kind == .Maybe || vf_kind == .Ptr || vf_kind == .Union || vf_kind == .Custom {
			is_null: bool
			uerr: Error
			vf_node, va, pending_tag, pending_arm, pending_rels, is_null, uerr = dump_unwrap_wrappers(
				plan, vf_node, va, cur_depth, &scr, opts, frames[:top], cur, sink, allocator,
			)
			if uerr != nil {
				if pending_rels > 0 {
					dump_release_temps(scr, int(pending_rels))
				}
				sync_cursor(w, buf, p)
				err_out^ = uerr
				return false
			}
			if is_null {
				if pending_rels > 0 {
					dump_release_temps(scr, int(pending_rels))
				}
				p = put_null(p)
				continue next
			}
			vf_kind = nodes[vf_node].kind
		}

		#partial switch vf_kind {
		case .Struct:
			if cur_depth >= tape.DEFAULT_DEPTH {
				if pending_rels > 0 {
					dump_release_temps(scr, int(pending_rels))
				}
				sync_cursor(w, buf, p)
				err_out^ = tape.Error(tape.Exceeded{kind = .Depth})
				return false
			}
			if cur.mode != .Root {
				if !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
					if pending_rels > 0 {
						dump_release_temps(scr, int(pending_rels))
					}
					sync_cursor(w, buf, p)
					err_out^ = runtime.Allocator_Error.Out_Of_Memory
					return false
				}
			}
			si := &structs[nodes[vf_node].struct_idx]
			init_aux: u32
			p, init_aux = open_container(p, true, false)
			sflags: Dump_Frame_Flags
			when HAS_FEATURES {
				if si.has_dump_omit || (si.has_optional && exclude_opt) {
					sflags += {.Check_Omit}
				}
				if opts.redact && si.has_secret {
					sflags += {.Check_Secret}
				}
			}
			cur = Dump_Frame{
				at        = va,
				si        = si,
				df        = raw_data(si.dump_fields),
				aux       = init_aux,
				mode      = .Struct,
				flags     = sflags,
				rel_count = pending_rels,
			}
			if pending_tag != nil {
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = grow(w, buf, p, SLOP, SLOP)
					if has_err(w) {
						sync_cursor(w, buf, p)
						return true
					}
				}
				kok: bool
				buf, p, limit, kok = put_member_key(w, buf, p, limit, &cur.aux, top + 1, pending_tag.tag_key)
				if !kok {
					sync_cursor(w, buf, p)
					err_out^ = dump_no_spelling()
					return false
				}
				arm_name := pending_tag.arms[pending_arm].name
				if wrote := put_string_inline(p, arm_name); wrote > 0 {
					p = p[wrote:]
				} else {
					vok: bool
					buf, p, limit, vok = put_string_sync(w, buf, p, limit, arm_name, SLOP)
					if !vok {
						sync_cursor(w, buf, p)
						err_out^ = dump_no_spelling()
						return false
					}
				}
			}
		case .Slice, .Dynamic, .Array, .Fixed_List:
			if cur_depth >= tape.DEFAULT_DEPTH {
				if pending_rels > 0 {
					dump_release_temps(scr, int(pending_rels))
				}
				sync_cursor(w, buf, p)
				err_out^ = tape.Error(tape.Exceeded{kind = .Depth})
				return false
			}
			tn := &nodes[vf_node]
			base, n := list_span(tn, rawptr(va))
			if n == 0 {
				p, _ = open_container(p, false, true)
				if pending_rels > 0 {
					dump_release_temps(scr, int(pending_rels))
				}
			} else {
				child := tn.child
				ctn := &nodes[child]
				prim_fast := (ctn.kind == .I64 || ctn.kind == .F64) && (true when !HAS_FEATURES else !has_redact_paths)
				if prim_fast {
					bad_idx: int
					if ctn.kind == .F64 {
						buf, p, limit, bad_idx = dump_put_prim_list(
							f64, base, n, uintptr(ctn.size), cur_depth, w, buf, p, limit, SLOP,
							grow, has_err, open_container, close_container, put_sep, put_i64, put_f64,
						)
					} else {
						buf, p, limit, bad_idx = dump_put_prim_list(
							i64, base, n, uintptr(ctn.size), cur_depth, w, buf, p, limit, SLOP,
							grow, has_err, open_container, close_container, put_sep, put_i64, put_f64,
						)
					}
					if pending_rels > 0 {
						dump_release_temps(scr, int(pending_rels))
					}
					if bad_idx >= 0 {
						sync_cursor(w, buf, p)
						err_out^ = dump_fail(frames[:top], cur, true, tape.Step(tape.Index(bad_idx)), sink, allocator, .Non_Finite)
						return false
					}
					if has_err(w) {
						sync_cursor(w, buf, p)
						return true
					}
				} else {
					if cur.mode != .Root {
						if !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
							if pending_rels > 0 {
								dump_release_temps(scr, int(pending_rels))
							}
							sync_cursor(w, buf, p)
							err_out^ = runtime.Allocator_Error.Out_Of_Memory
							return false
						}
					}
					p, _ = open_container(p, false, false)
					cur = Dump_Frame{
						at        = base,
						idx       = 0,
						count     = n,
						node_idx  = child,
						stride    = u32(ctn.size),
						aux       = 0,
						mode      = .List,
						elem_kind = ctn.kind,
						rel_count = pending_rels,
					}
				}
			}
		case .Map:
			if cur_depth >= tape.DEFAULT_DEPTH {
				if pending_rels > 0 {
					dump_release_temps(scr, int(pending_rels))
				}
				sync_cursor(w, buf, p)
				err_out^ = tape.Error(tape.Exceeded{kind = .Depth})
				return false
			}
			tn := &nodes[vf_node]
			rm := (^runtime.Raw_Map)(va)
			if rm.len == 0 {
				p, _ = open_container(p, true, true)
				if pending_rels > 0 {
					dump_release_temps(scr, int(pending_rels))
				}
			} else {
				entries, merr := dump_open_map_entries(&scr, plan, tn, rawptr(va), opts, allocator)
				if merr != nil {
					if pending_rels > 0 {
						dump_release_temps(scr, int(pending_rels))
					}
					sync_cursor(w, buf, p)
					err_out^ = merr
					return false
				}
				if len(entries) == 0 {
					p, _ = open_container(p, true, true)
					if pending_rels > 0 {
						dump_release_temps(scr, int(pending_rels))
					}
				} else {
					if cur.mode != .Root {
						if !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
							dump_release_temps(scr, int(pending_rels) + 1)
							sync_cursor(w, buf, p)
							err_out^ = runtime.Allocator_Error.Out_Of_Memory
							return false
						}
					}
					init_aux: u32
					p, init_aux = open_container(p, true, false)
					child := tn.child
					cur = Dump_Frame{
						at        = uintptr(raw_data(entries)),
						idx       = 0,
						count     = len(entries),
						node_idx  = child,
						aux       = init_aux,
						mode      = .Map,
						elem_kind = nodes[child].kind,
						rel_count = pending_rels + 1,
					}
				}
			}
		case:
			serr: Error
			buf, p, limit, serr = dump_put_cold_scalar(
				plan, vf_node, va, cur_depth, &scr, opts, frames[:top], cur, sink, allocator,
				w, buf, p, limit, SLOP,
				grow, has_err, put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
				put_string_inline, put_string_sync, open_container, close_container, put_sep, put_member_key,
			)
			if pending_rels > 0 {
				dump_release_temps(scr, int(pending_rels))
			}
			if serr != nil {
				sync_cursor(w, buf, p)
				err_out^ = serr
				return false
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Frame stack & lazy scratch helpers
// ---------------------------------------------------------------------------

@(private = "file", require_results)
dump_push_frame :: #force_inline proc(frames: ^[^]Dump_Frame, top, cap_frames: ^int, f: Dump_Frame, allocator: runtime.Allocator) -> bool #no_bounds_check {
	if top^ == cap_frames^ {
		if !dump_grow_frames(frames, top^, cap_frames, allocator) {
			return false
		}
	}
	frames^[top^] = f
	top^ += 1
	return true
}

@(private = "file", cold, require_results)
dump_grow_frames :: #force_no_inline proc(frames: ^[^]Dump_Frame, top: int, cap_frames: ^int, allocator: runtime.Allocator) -> bool {
	if allocator.procedure == nil {
		return false
	}
	new_cap := cap_frames^ * 2
	raw, err := runtime.mem_alloc_non_zeroed(new_cap * size_of(Dump_Frame), align_of(Dump_Frame), allocator)
	if err != nil || len(raw) < new_cap * size_of(Dump_Frame) || raw_data(raw) == nil {
		return false
	}
	dst := ([^]Dump_Frame)(raw_data(raw))
	intrinsics.mem_copy_non_overlapping(dst, frames^, top * size_of(Dump_Frame))
	if cap_frames^ > DUMP_INLINE_FRAMES {
		runtime.mem_free_with_size(frames^, cap_frames^ * size_of(Dump_Frame), allocator)
	}
	frames^ = dst
	cap_frames^ = new_cap
	return true
}

@(private = "file")
dump_free_frames :: #force_inline proc(frames: [^]Dump_Frame, cap_frames: int, allocator: runtime.Allocator) {
	if cap_frames > DUMP_INLINE_FRAMES {
		runtime.mem_free_with_size(frames, cap_frames * size_of(Dump_Frame), allocator)
	}
}

@(private = "file", cold, require_results)
dump_scratch_ensure :: #force_no_inline proc(scr: ^^Dump_Scratch, plan: ^Type_Plan, opts: Dump_Opts, allocator: runtime.Allocator) -> (^Dump_Scratch, runtime.Allocator_Error) {
	if scr^ != nil {
		return scr^, nil
	}
	if allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	raw, err := runtime.mem_alloc(size_of(Dump_Scratch), align_of(Dump_Scratch), allocator)
	if err != nil || len(raw) < size_of(Dump_Scratch) || raw_data(raw) == nil {
		return nil, err if err != nil else .Out_Of_Memory
	}
	s := (^Dump_Scratch)(raw_data(raw))
	s.allocator = allocator
	mem.dynamic_arena_init(&s.arena, allocator, allocator, block_size = 16 * 1024)
	da := mem.dynamic_arena_allocator(&s.arena)
	s.omit = Dump_Omit{plan = plan, opts = opts, scratch = da}
	s.releases.allocator = da
	scr^ = s
	return s, nil
}

@(private = "file", cold)
dump_scratch_vals :: #force_no_inline proc(s: ^Dump_Scratch) -> ^runtime.Arena {
	if !s.vals_ready {
		s.vals = {backing_allocator = mem.dynamic_arena_allocator(&s.arena), minimum_block_size = 16 << 10}
		s.vals_ready = true
	}
	return &s.vals
}

@(private = "file", cold)
dump_scratch_destroy :: #force_no_inline proc(s: ^Dump_Scratch) {
	dump_omit_destroy(&s.omit)
	if s.vals_ready {
		runtime.arena_destroy(&s.vals)
	}
	mem.dynamic_arena_destroy(&s.arena)
	runtime.mem_free_with_size(s, size_of(Dump_Scratch), s.allocator)
}

@(private = "file", cold)
dump_release_temps :: #force_no_inline proc(s: ^Dump_Scratch, count: int) {
	if s == nil {
		return
	}
	for _ in 0 ..< count {
		if len(s.releases) > 0 {
			runtime.arena_temp_end(pop(&s.releases))
		}
	}
}

@(private = "file", cold, require_results)
dump_open_map_entries :: #force_no_inline proc(
	scr: ^^Dump_Scratch, plan: ^Type_Plan, tn: ^Type_Node, map_ptr: rawptr,
	opts: Dump_Opts, allocator: runtime.Allocator,
) -> (entries: []Sorted_Map_Entry, err: runtime.Allocator_Error) {
	s := dump_scratch_ensure(scr, plan, opts, allocator) or_return
	vals := dump_scratch_vals(s)
	temp := runtime.arena_temp_begin(vals)
	collected, merr := collect_sorted_map_entries(tn.ti, map_ptr, runtime.arena_allocator(vals))
	if merr != nil {
		runtime.arena_temp_end(temp)
		return nil, merr
	}
	if len(collected) == 0 {
		runtime.arena_temp_end(temp)
		return nil, nil
	}
	if _, rerr := append(&s.releases, temp); rerr != nil {
		runtime.arena_temp_end(temp)
		return nil, rerr
	}
	return collected, nil
}

// ---------------------------------------------------------------------------
// Fast omit, path redaction, and error pointer reconstruction
// ---------------------------------------------------------------------------

@(private = "file", cold, require_results)
dump_field_omitted_fast :: #force_no_inline proc(
	plan: ^Type_Plan, si: ^Struct_Info, df: ^Dump_Field, struct_ptr: rawptr,
	opts: Dump_Opts, scr: ^^Dump_Scratch, allocator: runtime.Allocator,
) -> bool {
	if df.flags & {.Omit_Unset, .Omit_Empty, .Optional} == {} {
		return false
	}
	field_ptr := rawptr(uintptr(struct_ptr) + uintptr(df.offset))
	ftn := &plan.nodes[df.node]
	if .Omit_Unset in df.flags && holds_null_value(plan, ftn, field_ptr) {
		return true
	}
	if .Omit_Empty in df.flags && is_empty_value(plan, ftn, field_ptr) {
		return true
	}
	if .Optional not_in df.flags {
		return false
	}
	if opts.exclude_none && holds_null_value(plan, ftn, field_ptr) {
		return true
	}
	if opts.exclude_unset && si.has_fields_set && .Read_Only not_in df.flags &&
	   !fields_set_has((^Fields_Set)(uintptr(struct_ptr) + si.fields_set_offset)^, int(df.field_idx)) {
		return true
	}
	if !opts.exclude_defaults {
		return false
	}
	s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
	if serr != nil {
		return false
	}
	return dump_field_equals_default(&s.omit, &si.fields[df.field_idx], ftn, field_ptr)
}

@(private = "file")
Dump_Path_View :: struct {
	frames: []Dump_Frame,
	cur:    Dump_Frame,
}

@(private = "file")
dump_path_seg_eq :: proc(v: Dump_Path_View, i: int, seg: string) -> bool #no_bounds_check {
	f := v.frames[i] if i < len(v.frames) else v.cur
	#partial switch f.mode {
	case .Struct:
		prev_df := intrinsics.ptr_offset(f.df, -1)
		return pointer_segment_equals(seg, f.si.fields[prev_df.field_idx].name)
	case .List:
		buf: [24]u8 = ---
		return seg == strconv.write_int(buf[:], i64(f.idx - 1), 10)
	case .Map, .Capture_Map:
		entries := ([^]Sorted_Map_Entry)(f.at)
		return pointer_segment_equals(seg, entries[f.idx - 1].key_text)
	}
	return false
}

@(private = "file", cold, require_results)
dump_redact_match :: #force_no_inline proc(frames: []Dump_Frame, cur: Dump_Frame, patterns: []string) -> bool {
	if cur.mode == .Root {
		return false
	}
	view := Dump_Path_View{frames = frames, cur = cur}
	return redact_match(patterns, view, len(frames) + 1, false, dump_path_seg_eq)
}

@(private = "file")
dump_no_spelling :: proc "contextless" () -> Error {
	return write.Error(write.Refused{0, .No_Spelling})
}

@(private = "file")
dump_is_non_finite :: proc "contextless" (f: f64) -> bool {
	return math.is_nan(f) || math.is_inf(f, 0)
}

@(private = "file")
dump_format_time_ptr :: proc(ptr: rawptr, buf: ^[40]u8) -> (string, bool) {
	return format_rfc3339_utc((^time.Time)(ptr)^, buf)
}

@(private = "file")
dump_format_uuid_ptr :: proc(ptr: rawptr, buf: ^[36]u8) -> string {
	return format_uuid((^uuid.Identifier)(ptr)^, buf)
}

@(private = "file")
dump_encode_b64_small :: proc(b: []u8, dst: []u8) -> (string, bool) {
	room, _ := spell.base64_room(len(b))
	if room > len(dst) {
		return "", false
	}
	return string(spell.base64_encode(dst[:room], b)), true
}

@(private = "file", cold)
dump_frame_step :: #force_inline proc "contextless" (f: Dump_Frame) -> tape.Step #no_bounds_check {
	#partial switch f.mode {
	case .Struct:
		prev_df := intrinsics.ptr_offset(f.df, -1)
		return tape.Step(tape.Name(f.si.fields[prev_df.field_idx].name))
	case .List:
		return tape.Step(tape.Index(f.idx - 1))
	case .Map, .Capture_Map:
		entries := ([^]Sorted_Map_Entry)(f.at)
		return tape.Step(tape.Name(entries[f.idx - 1].key_text))
	}
	return tape.Step(tape.Index(0))
}

@(private = "file", cold, require_results)
dump_fail :: #force_no_inline proc(
	frames: []Dump_Frame, cur: Dump_Frame, has_extra: bool, extra_step: tape.Step,
	sink: ^Sink, allocator: runtime.Allocator, kind: Error_Kind, operand := "", want := Want{},
) -> Error {
	if sink == nil && kind != .Duplicate_Key {
		return Model_Error{kind = kind, want = want}
	}
	base_n := 0 if cur.mode == .Root else len(frames) + 1
	total := base_n + (1 if has_extra else 0)
	inline_steps: [64]tape.Step = ---
	steps: []tape.Step
	heap_steps := false
	if total <= len(inline_steps) {
		steps = inline_steps[:total]
	} else {
		mem_steps, aerr := make([]tape.Step, total, allocator)
		if aerr != nil {
			return aerr
		}
		steps = mem_steps
		heap_steps = true
	}
	defer if heap_steps {
		delete(steps, allocator)
	}
	if cur.mode != .Root {
		for i in 0 ..< len(frames) {
			steps[i] = dump_frame_step(frames[i])
		}
		steps[len(frames)] = dump_frame_step(cur)
	}
	if has_extra {
		steps[base_n] = extra_step
	}
	first: Model_Error
	oom := false
	_ = record_failure(sink, &first, &oom, allocator, kind, 0, steps, operand, want, false, false)
	if oom {
		error_destroy(first, allocator)
		return runtime.Allocator_Error.Out_Of_Memory
	}
	return first
}

// ---------------------------------------------------------------------------
// Cold wrappers, primitive lists, scalars, bit_set, and rules.Value
// ---------------------------------------------------------------------------

@(private = "file", cold, require_results)
dump_unwrap_wrappers :: #force_no_inline proc(
	plan: ^Type_Plan,
	node_idx: i32,
	va: uintptr,
	cur_depth: int,
	scr: ^^Dump_Scratch,
	opts: Dump_Opts,
	frames: []Dump_Frame,
	cur: Dump_Frame,
	sink: ^Sink,
	allocator: runtime.Allocator,
) -> (out_node: i32, out_va: uintptr, tag: ^Union_Info, arm: u32, rels: u8, is_null: bool, err: Error) #no_bounds_check {
	nodes := raw_data(plan.nodes)
	nidx := node_idx
	at := va
	ptr_hops := 0
	for _ in 0 ..< tape.DEFAULT_DEPTH {
		tn := &nodes[nidx]
		#partial switch tn.kind {
		case .Maybe:
			if !maybe_is_set(tn, rawptr(at)) {
				return nidx, at, tag, arm, rels, true, nil
			}
			nidx = tn.child
		case .Ptr:
			inner := (^rawptr)(at)^
			if inner == nil {
				return nidx, at, tag, arm, rels, true, nil
			}
			ptr_hops += 1
			if cur_depth + ptr_hops > tape.DEFAULT_DEPTH {
				return nidx, at, tag, arm, rels, false, tape.Error(tape.Exceeded{kind = .Depth})
			}
			nidx = tn.child
			at = uintptr(inner)
		case .Union:
			u := &plan.unions[tn.union_idx]
			arm_idx := int(read_union_tag(rawptr(at), u.tag_offset, u.tag_size)) - (0 if u.no_nil else 1)
			if arm_idx < 0 {
				return nidx, at, tag, arm, rels, true, nil
			}
			if arm_idx >= len(u.arms) {
				return nidx, at, tag, arm, rels, false, dump_fail(frames, cur, false, {}, sink, allocator, .No_Arm)
			}
			ua := u.arms[arm_idx]
			if u.mode == .Tag && u.tag_key != "" && ua.is_struct && ua.name != "" {
				tag = u
				arm = u32(arm_idx)
			} else {
				tag = nil
				arm = 0
			}
			nidx = ua.node
		case .Custom:
			c := &plan.customs[tn.custom_idx]
			ctn := &nodes[tn.child]
			s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
			if serr != nil {
				return nidx, at, tag, arm, rels, false, serr
			}
			vals := dump_scratch_vals(s)
			temp := runtime.arena_temp_begin(vals)
			va_alloc := runtime.arena_allocator(vals)
			cbuf, cerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, va_alloc)
			if cerr != nil {
				runtime.arena_temp_end(temp)
				return nidx, at, tag, arm, rels, false, cerr
			}
			if ck := c.convert_to(c.to, rawptr(at), raw_data(cbuf), va_alloc); ck != .None {
				runtime.arena_temp_end(temp)
				return nidx, at, tag, arm, rels, false, dump_fail(frames, cur, false, {}, sink, allocator, ck)
			}
			if _, rerr := append(&s.releases, temp); rerr != nil {
				runtime.arena_temp_end(temp)
				return nidx, at, tag, arm, rels, false, rerr
			}
			rels += 1
			nidx = tn.child
			at = uintptr(raw_data(cbuf))
		case:
			return nidx, at, tag, arm, rels, false, nil
		}
	}
	return nidx, at, tag, arm, rels, false, tape.Error(tape.Exceeded{kind = .Depth})
}

@(private = "file", require_results)
dump_put_prim_list :: #force_no_inline proc(
	$T: typeid, data: uintptr, n: int, stride: uintptr, depth: int,
	w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_i64: proc "contextless" (p: [^]u8, val: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, int) #no_bounds_check {
	buf, p, limit := buf0, p0, limit0
	p, _ = open_container(p, false, false)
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
			ok: bool
			if p, ok = put_f64(p, (^f64)(ea)^); !ok {
				return buf, p, limit, i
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

@(private = "file", cold, require_results)
dump_put_cold_scalar :: #force_no_inline proc(
	plan: ^Type_Plan,
	node_idx: i32,
	va: uintptr,
	depth: int,
	scr: ^^Dump_Scratch,
	opts: Dump_Opts,
	frames: []Dump_Frame,
	cur: Dump_Frame,
	sink: ^Sink,
	allocator: runtime.Allocator,
	w: ^$W,
	buf0, p0, limit0: [^]u8,
	slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, val: i64) -> [^]u8,
	$put_u64: proc "contextless" (p: [^]u8, val: u64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_f32: proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool),
	$put_raw_number: proc(w: ^W, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, Error) #no_bounds_check {
	buf, p, limit := buf0, p0, limit0
	tn := &plan.nodes[node_idx]
	ptr := rawptr(va)

	emit_str :: #force_inline proc(
		w: ^W, buf, p, limit: [^]u8, s: string, slop: int,
	) -> ([^]u8, [^]u8, [^]u8, Error) #no_bounds_check {
		if wrote := put_string_inline(p, s); wrote > 0 {
			return buf, p[wrote:], limit, nil
		}
		nb, np, nl, ok := put_string_sync(w, buf, p, limit, s, slop)
		if !ok {
			return nb, np, nl, dump_no_spelling()
		}
		return nb, np, nl, nil
	}

	#partial switch tn.kind {
	case .String, .Email:
		return emit_str(w, buf, p, limit, (^string)(ptr)^, slop)
	case .Cstring:
		cs := (^cstring)(ptr)^
		if cs == nil {
			return buf, put_null(p), limit, nil
		}
		return emit_str(w, buf, p, limit, string(cs), slop)
	case .Bool:
		return buf, put_bool(p, (^bool)(ptr)^), limit, nil
	case .Bool_Wide:
		return buf, put_bool(p, read_wide_bool(ptr, tn.size)), limit, nil
	case .I8 ..= .I64:
		return buf, put_i64(p, read_signed_int(ptr, tn.kind)), limit, nil
	case .U8 ..= .U64:
		return buf, put_u64(p, read_unsigned_int(ptr, tn.kind)), limit, nil
	case .F32:
		ok: bool
		if p, ok = put_f32(p, (^f32)(ptr)^); !ok {
			return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Non_Finite)
		}
		return buf, p, limit, nil
	case .F64:
		ok: bool
		if p, ok = put_f64(p, (^f64)(ptr)^); !ok {
			return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Non_Finite)
		}
		return buf, p, limit, nil
	case .Enum:
		ei := &plan.enums[tn.enum_idx]
		ev := read_enum_value(ptr, tn.size, ei.ti)
		for val, i in ei.values {
			if val == ev {
				if ei.by_name {
					return emit_str(w, buf, p, limit, ei.names[i], slop)
				}
				if ei.is_unsigned {
					return buf, put_u64(p, u64(ev)), limit, nil
				}
				return buf, put_i64(p, ev), limit, nil
			}
		}
		return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Not_A_Member)
	case .Time:
		tbuf: [40]u8 = ---
		s, ok := dump_format_time_ptr(ptr, &tbuf)
		if !ok {
			return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Bad_Format)
		}
		return emit_str(w, buf, p, limit, s, slop)
	case .Uuid:
		ubuf: [36]u8 = ---
		s := dump_format_uuid_ptr(ptr, &ubuf)
		return emit_str(w, buf, p, limit, s, slop)
	case .Bytes, .Base64:
		b := (^[]u8)(ptr)^
		if len(b) == 0 {
			return emit_str(w, buf, p, limit, "", slop)
		}
		stack_b64: [512]u8 = ---
		if enc, fit := dump_encode_b64_small(b, stack_b64[:]); fit {
			return emit_str(w, buf, p, limit, enc, slop)
		}
		s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
		if serr != nil {
			return buf, p, limit, serr
		}
		vals := dump_scratch_vals(s)
		temp := runtime.arena_temp_begin(vals)
		defer runtime.arena_temp_end(temp)
		enc, eerr := encode_base64(b, runtime.arena_allocator(vals))
		if eerr != nil {
			return buf, p, limit, eerr
		}
		return emit_str(w, buf, p, limit, enc, slop)
	case .Hex:
		h := (^Hex)(ptr)^
		if len(h) == 0 {
			return emit_str(w, buf, p, limit, "", slop)
		}
		if len(h) <= 256 {
			stack_hex: [512]u8 = ---
			for b, i in ([]u8)(h) {
				stack_hex[2 * i] = DUMP_HEX_DIGITS[b >> 4]
				stack_hex[2 * i + 1] = DUMP_HEX_DIGITS[b & 0xF]
			}
			return emit_str(w, buf, p, limit, string(stack_hex[:2 * len(h)]), slop)
		}
		s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
		if serr != nil {
			return buf, p, limit, serr
		}
		vals := dump_scratch_vals(s)
		temp := runtime.arena_temp_begin(vals)
		defer runtime.arena_temp_end(temp)
		enc, eerr := encode_hex(h, runtime.arena_allocator(vals))
		if eerr != nil {
			return buf, p, limit, eerr
		}
		return emit_str(w, buf, p, limit, enc, slop)
	case .Number_Text:
		nt := (^Number_Text)(ptr)^
		if nt.text == "" {
			return buf, put_null(p), limit, nil
		}
		ok: bool
		buf, p, limit, ok = put_raw_number(w, buf, p, limit, nt.text, slop)
		if !ok {
			return buf, p, limit, dump_no_spelling()
		}
		return buf, p, limit, nil
	case .Decimal:
		d := (^Decimal)(ptr)^
		text := d.text if d.text != "" else "0"
		ok: bool
		buf, p, limit, ok = put_raw_number(w, buf, p, limit, text, slop)
		if !ok {
			return buf, p, limit, dump_no_spelling()
		}
		return buf, p, limit, nil
	case .Bit_Set:
		if depth >= tape.DEFAULT_DEPTH {
			return buf, p, limit, tape.Error(tape.Exceeded{kind = .Depth})
		}
		p, _ = open_container(p, false, false)
		aux := u32(0)
		bytes := ([^]u8)(ptr)[:tn.size]
		for bit in 0 ..< tn.count {
			if (bytes[bit / 8] >> uint(bit % 8)) & 1 == 0 {
				continue
			}
			val := tn.bit_lower + i64(bit)
			if tn.enum_idx >= 0 {
				ei := &plan.enums[tn.enum_idx]
				for ev, i in ei.values {
					if ev != val {
						continue
					}
					if uintptr(p) > uintptr(limit) {
						buf, p, limit = grow(w, buf, p, slop, slop)
						if has_err(w) {
							return buf, p, limit, nil
						}
					}
					buf, p, limit, _ = put_sep(w, buf, p, limit, &aux, depth + 1)
					if ei.by_name {
						err: Error
						buf, p, limit, err = emit_str(w, buf, p, limit, ei.names[i], slop)
						if err != nil {
							return buf, p, limit, err
						}
					} else {
						p = put_i64(p, val)
					}
					break
				}
			} else {
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = grow(w, buf, p, slop, slop)
					if has_err(w) {
						return buf, p, limit, nil
					}
				}
				buf, p, limit, _ = put_sep(w, buf, p, limit, &aux, depth + 1)
				p = put_i64(p, val)
			}
		}
		buf, p, limit = close_container(w, buf, p, limit, false, aux, depth)
		return buf, p, limit, nil
	case .Value:
		return dump_rules_value(
			(^rules.Value)(ptr)^, depth, scr, plan, opts, frames, cur, sink, allocator,
			w, buf, p, limit, slop,
			grow, has_err, put_null, put_bool, put_raw_number,
			put_string_inline, put_string_sync, open_container, close_container, put_sep, put_member_key,
		)
	case .Raw:
		return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Unsupported, want = {text = "Raw"})
	case:
		return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Unsupported)
	}
}

@(private = "file", cold, require_results)
dump_rules_value :: #force_no_inline proc(
	root_val: rules.Value,
	base_depth: int,
	scr: ^^Dump_Scratch,
	plan: ^Type_Plan,
	opts: Dump_Opts,
	frames: []Dump_Frame,
	cur: Dump_Frame,
	sink: ^Sink,
	allocator: runtime.Allocator,
	w: ^$W,
	buf0, p0, limit0: [^]u8,
	slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_raw_number: proc(w: ^W, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, Error) {
	Val_Level :: struct {
		is_obj: bool,
		aux:    u32,
	}
	Tok_Adapter :: struct {
		w:           ^W,
		buf, p, lim: [^]u8,
		base_depth:  int,
		slop:        int,
		levels:      [dynamic]Val_Level,
	}
	take_tok :: proc(ad: ^Tok_Adapter, kind: write.Token_Kind, text: string) -> write.Error {
		if has_err(ad.w) {
			return nil
		}
		if uintptr(ad.p) > uintptr(ad.lim) {
			ad.buf, ad.p, ad.lim = grow(ad.w, ad.buf, ad.p, ad.slop, ad.slop)
			if has_err(ad.w) {
				return nil
			}
		}
		switch kind {
		case .Key:
			lvl := &ad.levels[len(ad.levels) - 1]
			ok: bool
			ad.buf, ad.p, ad.lim, ok = put_member_key(ad.w, ad.buf, ad.p, ad.lim, &lvl.aux, ad.base_depth + len(ad.levels), text)
			if !ok {
				return write.Refused{0, .No_Spelling}
			}
			return nil
		case .Close:
			lvl := pop(&ad.levels)
			ad.buf, ad.p, ad.lim = close_container(ad.w, ad.buf, ad.p, ad.lim, lvl.is_obj, lvl.aux, ad.base_depth + len(ad.levels))
			return nil
		case .Object, .Array, .String, .Number, .True, .False, .Null:
			if len(ad.levels) > 0 {
				lvl := &ad.levels[len(ad.levels) - 1]
				if !lvl.is_obj {
					ad.buf, ad.p, ad.lim, _ = put_sep(ad.w, ad.buf, ad.p, ad.lim, &lvl.aux, ad.base_depth + len(ad.levels))
				}
			}
			switch kind {
			case .Object, .Array:
				is_obj := kind == .Object
				init_aux: u32
				ad.p, init_aux = open_container(ad.p, is_obj, false)
				if _, aerr := append(&ad.levels, Val_Level{is_obj = is_obj, aux = init_aux}); aerr != nil {
					return aerr
				}
			case .String:
				if wrote := put_string_inline(ad.p, text); wrote > 0 {
					ad.p = ad.p[wrote:]
				} else {
					ok: bool
					ad.buf, ad.p, ad.lim, ok = put_string_sync(ad.w, ad.buf, ad.p, ad.lim, text, ad.slop)
					if !ok {
						return write.Refused{0, .No_Spelling}
					}
				}
			case .Number:
				ok: bool
				ad.buf, ad.p, ad.lim, ok = put_raw_number(ad.w, ad.buf, ad.p, ad.lim, text, ad.slop)
				if !ok {
					return write.Refused{0, .No_Spelling}
				}
			case .True:
				ad.p = put_bool(ad.p, true)
			case .False:
				ad.p = put_bool(ad.p, false)
			case .Null:
				ad.p = put_null(ad.p)
			case .Key, .Close:
			}
		}
		return nil
	}

	s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
	if serr != nil {
		return buf0, p0, limit0, serr
	}
	vals := dump_scratch_vals(s)
	temp := runtime.arena_temp_begin(vals)
	defer runtime.arena_temp_end(temp)
	va_alloc := runtime.arena_allocator(vals)

	ad := Tok_Adapter{
		w          = w,
		buf        = buf0,
		p          = p0,
		lim        = limit0,
		base_depth = base_depth,
		slop       = slop,
	}
	ad.levels.allocator = va_alloc

	VFrame :: struct {
		kind: enum u8 { Val, Key, Close },
		val:  rules.Value,
		key:  string,
	}
	vstack, verr := make([dynamic]VFrame, 0, 16, va_alloc)
	if verr != nil {
		return ad.buf, ad.p, ad.lim, verr
	}
	if _, aerr := append(&vstack, VFrame{kind = .Val, val = root_val}); aerr != nil {
		return ad.buf, ad.p, ad.lim, aerr
	}
	unwrap_werr :: #force_inline proc "contextless" (werr: write.Error) -> Error {
		if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
			return aerr
		}
		return werr
	}

	nbuf: [128]u8 = ---
	for len(vstack) > 0 {
		f := pop(&vstack)
		switch f.kind {
		case .Key:
			if werr := take_tok(&ad, .Key, f.key); werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
			continue
		case .Close:
			if werr := take_tok(&ad, .Close, ""); werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
			continue
		case .Val:
		}
		switch x in f.val {
		case rules.Null, nil:
			if werr := take_tok(&ad, .Null, ""); werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
		case bool:
			if werr := take_tok(&ad, .True if x else .False, ""); werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
		case i64, u64, f64, rules.Number_Text:
			if fv, is_f64 := x.(f64); is_f64 && dump_is_non_finite(fv) {
				return ad.buf, ad.p, ad.lim, dump_fail(frames, cur, false, {}, sink, allocator, .Non_Finite)
			}
			ntext, owned, ok := rules.value_number_text(f.val, nbuf[:], va_alloc)
			if !ok {
				if owned {
					delete(ntext, va_alloc)
				}
				return ad.buf, ad.p, ad.lim, dump_fail(frames, cur, false, {}, sink, allocator, .Non_Finite)
			}
			werr := take_tok(&ad, .Number, ntext)
			if owned {
				delete(ntext, va_alloc)
			}
			if werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
		case string:
			if werr := take_tok(&ad, .String, x); werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
		case []rules.Value:
			if werr := take_tok(&ad, .Array, ""); werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
			if _, aerr := append(&vstack, VFrame{kind = .Close}); aerr != nil {
				return ad.buf, ad.p, ad.lim, aerr
			}
			for i := len(x) - 1; i >= 0; i -= 1 {
				if _, aerr := append(&vstack, VFrame{kind = .Val, val = x[i]}); aerr != nil {
					return ad.buf, ad.p, ad.lim, aerr
				}
			}
		case []rules.Member_Value:
			if werr := take_tok(&ad, .Object, ""); werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
			if _, aerr := append(&vstack, VFrame{kind = .Close}); aerr != nil {
				return ad.buf, ad.p, ad.lim, aerr
			}
			for i := len(x) - 1; i >= 0; i -= 1 {
				if _, aerr := append(&vstack, VFrame{kind = .Val, val = x[i].value}, VFrame{kind = .Key, key = x[i].key}); aerr != nil {
					return ad.buf, ad.p, ad.lim, aerr
				}
			}
		case rules.Node_Ref:
			if x.doc == nil || int(x.node) >= len(x.doc.nodes) {
				if werr := take_tok(&ad, .Null, ""); werr != nil {
					return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
				}
			} else if werr := write.tokens_of(x.doc, x.node, &ad, take_tok, va_alloc); werr != nil {
				return ad.buf, ad.p, ad.lim, unwrap_werr(werr)
			}
		}
	}
	return ad.buf, ad.p, ad.lim, nil
}
