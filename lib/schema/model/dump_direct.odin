// Format-agnostic direct model dumper specialized at compile time on format emitter callbacks.
// Walks a compiled `Type_Plan` with register-cached `(buf, p, limit)`, zero-allocation fast entry
// when omit/redact/capture/check are inactive, inline frame stack, and lazy scratch allocation.
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(private = "file")
DUMP_INLINE_FRAMES :: 32

@(private = "file")
DUMP_DEPTH_LIMIT :: tape.DEFAULT_DEPTH

@(private)
Dump_Frame_Mode :: enum u8 {
	Root,
	Struct,
	List,
	Map,
	Capture_Map,
}

@(private)
Dump_Frame_Flag :: enum u8 {
	Check_Omit,
	Check_Secret,
}

@(private)
Dump_Frame_Flags :: bit_set[Dump_Frame_Flag; u8]

@(private)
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
@(private)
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
// Pass `$NEEDS_COUNT: bool` after `$SPLIT_FAST` for definite-length binary formats (CBOR Preferred/Deterministic, MessagePack);
// omitting `$NEEDS_COUNT` defaults to `false` with zero extra instructions.
dump_direct_raw :: proc {
	dump_direct_raw_default,
	dump_direct_raw_counted,
}

@(require_results)
dump_direct_raw_default :: #force_inline proc(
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
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> bool {
	return dump_direct_raw_counted(
		mv, v, opts, sink, allocator, w, err_out,
		SLOP, USE_PREENCODED_KEYS, SPLIT_FAST, false,
		buf_state, sync_cursor, grow, has_err,
		put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_fast_key, put_member_key,
	)
}

@(require_results)
dump_direct_raw_counted :: #force_inline proc(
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
	$NEEDS_COUNT: bool,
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
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> (np: [^]u8, init_aux: u32),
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
				SLOP, USE_PREENCODED_KEYS, false, NEEDS_COUNT,
				buf_state, sync_cursor, grow, has_err,
				put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
				put_string_inline, put_string_sync,
				open_container, close_container, put_sep, put_fast_key, put_member_key,
			)
		}
	}
	return dump_direct_loop_features(
		plan, v, opts, sink, allocator, w, err_out,
		SLOP, USE_PREENCODED_KEYS, NEEDS_COUNT,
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
	$NEEDS_COUNT: bool,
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
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> bool {
	return dump_direct_loop(
		plan, v, opts, sink, allocator, w, err_out,
		SLOP, USE_PREENCODED_KEYS, true, NEEDS_COUNT,
		buf_state, sync_cursor, grow, has_err,
		put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_fast_key, put_member_key,
	)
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
	$NEEDS_COUNT: bool,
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
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> bool #no_bounds_check {
	grow_or_err :: #force_inline proc(w: ^W, buf, p, limit: [^]u8) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		if uintptr(p) > uintptr(limit) {
			nb, np, nl := grow(w, buf, p, SLOP, SLOP)
			if has_err(w) {
				sync_cursor(w, nb, np)
				return nb, np, nl, true
			}
			return nb, np, nl, false
		}
		return buf, p, limit, false
	}
	fail :: #force_inline proc(w: ^W, buf, p: [^]u8, err_out: ^Error, err: Error, scr: ^Dump_Scratch = nil, rels: int = 0) -> bool {
		if rels > 0 {
			dump_release_temps(scr, rels)
		}
		sync_cursor(w, buf, p)
		err_out^ = err
		return false
	}
	emit_key :: #force_inline proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, err_out: ^Error) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		nb, np, nl, ok := put_member_key(w, buf, p, limit, aux, depth, name)
		if !ok {
			return nb, np, nl, fail(w, nb, np, err_out, dump_no_spelling())
		}
		return nb, np, nl, true
	}
	emit_str :: #force_inline proc(w: ^W, buf, p, limit: [^]u8, s: string, err_out: ^Error) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		nb, np, nl, ok := dump_put_str(w, buf, p, limit, s, SLOP, put_string_inline, put_string_sync)
		if !ok {
			return nb, np, nl, fail(w, nb, np, err_out, dump_no_spelling())
		}
		return nb, np, nl, true
	}
	release :: #force_inline proc(scr: ^Dump_Scratch, rels: u8) {
		if rels > 0 {
			dump_release_temps(scr, int(rels))
		}
	}

	when USE_PREENCODED_KEYS {
		keys := raw_data(plan.quoted_keys)
	}
	exclude_opt := false
	when HAS_FEATURES {
		redact_mask := resolve_redact_mask(opts.redact_mask)
		has_redact_paths := len(opts.redact_paths) > 0
		exclude_opt = opts.exclude_none || opts.exclude_unset || opts.exclude_defaults
	}
	inline_frames: [DUMP_INLINE_FRAMES]Dump_Frame = ---
	frames := raw_data(inline_frames[:])
	top, cap_frames := 0, DUMP_INLINE_FRAMES
	defer hook.free_stack(frames, cap_frames, DUMP_INLINE_FRAMES, allocator)

	scr: ^Dump_Scratch = nil
	defer if scr != nil {
		dump_scratch_destroy(scr)
	}

	nodes := raw_data(plan.nodes)
	structs := raw_data(plan.structs)
	buf, p, limit := buf_state(w, SLOP)
	stop, ok: bool

	root_tn := &nodes[plan.root]
	cur: Dump_Frame
	if intrinsics.expect(root_tn.kind == .Struct, true) {
		if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
			return true
		}
		si := &structs[root_tn.struct_idx]
		cnt := u64(0)
		when NEEDS_COUNT {
			when HAS_FEATURES {
				cnt = dump_count_struct_fields(plan, si, uintptr(v), opts, exclude_opt, false, &scr, allocator)
			} else {
				cnt = u64(len(si.dump_fields) - 1)
			}
			if cnt == 0 {
				p, _ = open_container(p, true, true, 0)
				sync_cursor(w, buf, p)
				return true
			}
		}
		p, cur = dump_struct_frame(si, uintptr(v), p, 0, cnt, exclude_opt, opts.redact, HAS_FEATURES, open_container)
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
			for {
				df := cur.df
				when USE_PREENCODED_KEYS && !HAS_FEATURES {
					ks := int(df.key_size)
					if ks != 0 {
						cur.df = intrinsics.ptr_offset(df, 1)
						if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
							return true
						}
						buf, p, limit = put_fast_key(w, buf, p, limit, &cur.aux, top + 1, keys[uint(df.key_off):], ks)
						vf_kind, vf_node, va = df.kind, df.node, cur.at + uintptr(df.offset)
						break
					}
				}
				if df.kind == .Invalid {
					break
				}
				cur.df = intrinsics.ptr_offset(df, 1)
				when HAS_FEATURES {
					if .Check_Omit in cur.flags && dump_field_omitted_fast(plan, cur.si, df, rawptr(cur.at), opts, &scr, allocator) {
						continue
					}
				}
				if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
					return true
				}
				when USE_PREENCODED_KEYS && HAS_FEATURES {
					if ks := int(df.key_size); ks != 0 {
						buf, p, limit = put_fast_key(w, buf, p, limit, &cur.aux, top + 1, keys[uint(df.key_off):], ks)
					} else if buf, p, limit, ok = emit_key(w, buf, p, limit, &cur.aux, top + 1, cur.si.fields[df.field_idx].name, err_out); !ok {
						return false
					}
				} else {
					if buf, p, limit, ok = emit_key(w, buf, p, limit, &cur.aux, top + 1, cur.si.fields[df.field_idx].name, err_out); !ok {
						return false
					}
				}
				when HAS_FEATURES {
					if (.Check_Secret in cur.flags && .Secret in df.flags) ||
					   (has_redact_paths && dump_redact_match(frames[:top], cur, opts.redact_paths)) {
						if buf, p, limit, ok = emit_str(w, buf, p, limit, redact_mask, err_out); !ok {
							return false
						}
						continue
					}
				}
				vf_kind, vf_node, va = df.kind, df.node, cur.at + uintptr(df.offset)
				break
			}

			if vf_kind == .Invalid {
				when HAS_FEATURES {
					if cur.si.capture_idx >= 0 {
						cap_rm := (^runtime.Raw_Map)(cur.at + cur.si.capture_offset)
						if cap_rm.len > 0 {
							cap_entries, cerr := dump_open_map_entries(&scr, plan, &nodes[cur.si.capture_node], rawptr(cur.at + cur.si.capture_offset), opts, allocator)
							if cerr != nil {
								return fail(w, buf, p, err_out, cerr)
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
						when NEEDS_COUNT {
							for up.idx < up.count {
								up.idx += 1
								if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
									return true
								}
								aux_one := u32(1)
								buf, p, limit, _ = put_sep(w, buf, p, limit, &aux_one, top)
								next_at := up.at
								up.at += uintptr(up.stride)
								cnt := u64(len(cur.si.dump_fields) - 1)
								when HAS_FEATURES {
									cnt = dump_count_struct_fields(plan, cur.si, next_at, opts, exclude_opt, false, &scr, allocator)
								}
								if cnt == 0 {
									p, _ = open_container(p, true, true, 0)
									if has_err(w) {
										sync_cursor(w, buf, p)
										return true
									}
									continue
								}
								init_aux: u32
								p, init_aux = open_container(p, true, false, cnt)
								cur.at = next_at
								cur.df = raw_data(cur.si.dump_fields)
								cur.aux = init_aux
								continue next
							}
						} else {
							up.idx += 1
							aux_one := u32(1)
							buf, p, limit, _ = put_sep(w, buf, p, limit, &aux_one, top)
							init_aux: u32
							p, init_aux = open_container(p, true, false, 0)
							cur.at = up.at
							cur.df = raw_data(cur.si.dump_fields)
							cur.aux = init_aux
							up.at += uintptr(up.stride)
							continue next
						}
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
				if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
					return true
				}
				buf, p, limit, _ = put_sep(w, buf, p, limit, &cur.aux, top + 1)
				va = cur.at
				cur.at += uintptr(cur.stride)
				when HAS_FEATURES {
					if has_redact_paths && dump_redact_match(frames[:top], cur, opts.redact_paths) {
						if buf, p, limit, ok = emit_str(w, buf, p, limit, redact_mask, err_out); !ok {
							return false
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
				if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
					return true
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
							return fail(w, buf, p, err_out, dump_fail(frames[:top], cur, false, {}, sink, allocator, .Duplicate_Key))
						}
					}
					if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
						return true
					}
					if buf, p, limit, ok = emit_key(w, buf, p, limit, &cur.aux, top + 1, e.key_text, err_out); !ok {
						return false
					}
					when HAS_FEATURES {
						if has_redact_paths && dump_redact_match(frames[:top], cur, opts.redact_paths) {
							if buf, p, limit, ok = emit_str(w, buf, p, limit, redact_mask, err_out); !ok {
								return false
							}
							continue next
						}
					}
					vf_kind, vf_node, va = cur.elem_kind, cur.node_idx, uintptr(e.val_ptr)
				}
			}
		}

		if pop_cur {
			release(scr, cur.rel_count)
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
			if buf, p, limit, ok = emit_str(w, buf, p, limit, (^string)(va)^, err_out); !ok {
				return false
			}
			continue next
		}
		if vf_kind == .I64 {
			p = put_i64(p, (^i64)(va)^)
			continue next
		}
		if vf_kind == .F64 {
			if p, ok = put_f64(p, (^f64)(va)^); !ok {
				return fail(w, buf, p, err_out, dump_fail(frames[:top], cur, false, {}, sink, allocator, .Non_Finite))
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
			if p, ok = put_f32(p, (^f32)(va)^); !ok {
				return fail(w, buf, p, err_out, dump_fail(frames[:top], cur, false, {}, sink, allocator, .Non_Finite))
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
			si := &structs[nodes[vf_node].struct_idx]
			cnt := u64(0)
			when NEEDS_COUNT {
				when HAS_FEATURES {
					cnt = dump_count_struct_fields(plan, si, va, opts, exclude_opt, false, &scr, allocator)
				} else {
					cnt = u64(len(si.dump_fields) - 1)
				}
				if cnt == 0 {
					if cur.mode != .Root && top + 1 >= DUMP_DEPTH_LIMIT {
						return fail(w, buf, p, err_out, tape.Error(tape.Exceeded{kind = .Depth}))
					}
					p, _ = open_container(p, true, true, 0)
					continue next
				}
			}
			if cur.mode != .Root {
				if top + 1 >= DUMP_DEPTH_LIMIT {
					return fail(w, buf, p, err_out, tape.Error(tape.Exceeded{kind = .Depth}))
				}
				if !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
					return fail(w, buf, p, err_out, runtime.Allocator_Error.Out_Of_Memory)
				}
			}
			p, cur = dump_struct_frame(si, va, p, 0, cnt, exclude_opt, opts.redact, HAS_FEATURES, open_container)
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
				return fail(w, buf, p, err_out, uerr, scr, int(pending_rels))
			}
			if is_null {
				release(scr, pending_rels)
				p = put_null(p)
				continue next
			}
			vf_kind = nodes[vf_node].kind
		}

		#partial switch vf_kind {
		case .Struct:
			if cur_depth >= DUMP_DEPTH_LIMIT {
				return fail(w, buf, p, err_out, tape.Error(tape.Exceeded{kind = .Depth}), scr, int(pending_rels))
			}
			si := &structs[nodes[vf_node].struct_idx]
			cnt := u64(0)
			when NEEDS_COUNT {
				when HAS_FEATURES {
					cnt = dump_count_struct_fields(plan, si, va, opts, exclude_opt, pending_tag != nil, &scr, allocator)
				} else {
					cnt = u64(len(si.dump_fields) - 1) + (1 if pending_tag != nil else 0)
				}
				if cnt == 0 {
					p, _ = open_container(p, true, true, 0)
					release(scr, pending_rels)
					continue next
				}
			}
			if cur.mode != .Root && !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
				return fail(w, buf, p, err_out, runtime.Allocator_Error.Out_Of_Memory, scr, int(pending_rels))
			}
			p, cur = dump_struct_frame(si, va, p, pending_rels, cnt, exclude_opt, opts.redact, HAS_FEATURES, open_container)
			if pending_tag != nil {
				if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
					return true
				}
				if buf, p, limit, ok = emit_key(w, buf, p, limit, &cur.aux, top + 1, pending_tag.tag_key, err_out); !ok {
					return false
				}
				if buf, p, limit, ok = emit_str(w, buf, p, limit, pending_tag.arms[pending_arm].name, err_out); !ok {
					return false
				}
			}
		case .Slice, .Dynamic, .Array, .Fixed_List:
			if cur_depth >= DUMP_DEPTH_LIMIT {
				return fail(w, buf, p, err_out, tape.Error(tape.Exceeded{kind = .Depth}), scr, int(pending_rels))
			}
			tn := &nodes[vf_node]
			base, n := list_span(tn, rawptr(va))
			if n == 0 {
				p, _ = open_container(p, false, true, 0)
				release(scr, pending_rels)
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
					release(scr, pending_rels)
					if bad_idx >= 0 {
						return fail(w, buf, p, err_out, dump_fail(frames[:top], cur, true, tape.Step(tape.Index(bad_idx)), sink, allocator, .Non_Finite))
					}
					if has_err(w) {
						sync_cursor(w, buf, p)
						return true
					}
				} else {
					if cur.mode != .Root && !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
						return fail(w, buf, p, err_out, runtime.Allocator_Error.Out_Of_Memory, scr, int(pending_rels))
					}
					p, _ = open_container(p, false, false, u64(n))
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
			if cur_depth >= DUMP_DEPTH_LIMIT {
				return fail(w, buf, p, err_out, tape.Error(tape.Exceeded{kind = .Depth}), scr, int(pending_rels))
			}
			tn := &nodes[vf_node]
			rm := (^runtime.Raw_Map)(va)
			if rm.len == 0 {
				p, _ = open_container(p, true, true, 0)
				release(scr, pending_rels)
			} else {
				entries, merr := dump_open_map_entries(&scr, plan, tn, rawptr(va), opts, allocator)
				if merr != nil {
					return fail(w, buf, p, err_out, merr, scr, int(pending_rels))
				}
				if len(entries) == 0 {
					p, _ = open_container(p, true, true, 0)
					release(scr, pending_rels)
				} else {
					if cur.mode != .Root && !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
						return fail(w, buf, p, err_out, runtime.Allocator_Error.Out_Of_Memory, scr, int(pending_rels) + 1)
					}
					init_aux: u32
					p, init_aux = open_container(p, true, false, u64(len(entries)))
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
				w, buf, p, limit, SLOP, NEEDS_COUNT,
				grow, has_err, put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
				put_string_inline, put_string_sync, open_container, close_container, put_sep, put_member_key,
			)
			release(scr, pending_rels)
			if serr != nil {
				return fail(w, buf, p, err_out, serr)
			}
		}
	}
}

@(private = "file", require_results)
dump_struct_frame :: #force_inline proc "contextless" (
	si: ^Struct_Info, at: uintptr, p: [^]u8, rel_count: u8, count: u64,
	exclude_opt, redact: bool,
	$HAS_FEATURES: bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> ([^]u8, u32),
) -> ([^]u8, Dump_Frame) #no_bounds_check {
	np, init_aux := open_container(p, true, false, count)
	sflags: Dump_Frame_Flags
	when HAS_FEATURES {
		if si.has_dump_omit || (si.has_optional && exclude_opt) {
			sflags += {.Check_Omit}
		}
		if redact && si.has_secret {
			sflags += {.Check_Secret}
		}
	} else {
		_ = exclude_opt
		_ = redact
	}
	return np, Dump_Frame{
		at        = at,
		si        = si,
		df        = raw_data(si.dump_fields),
		aux       = init_aux,
		mode      = .Struct,
		flags     = sflags,
		rel_count = rel_count,
	}
}

@(private, require_results)
dump_put_str :: #force_inline proc(
	w: ^$W, buf, p, limit: [^]u8, s: string, slop: int,
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	if wrote := put_string_inline(p, s); wrote > 0 {
		return buf, p[wrote:], limit, true
	}
	return put_string_sync(w, buf, p, limit, s, slop)
}

@(private = "file", require_results)
dump_push_frame :: #force_inline proc(frames: ^[^]Dump_Frame, top, cap_frames: ^int, f: Dump_Frame, allocator: runtime.Allocator) -> bool #no_bounds_check {
	if top^ == cap_frames^ {
		if hook.grow_stack(frames, cap_frames, DUMP_INLINE_FRAMES, allocator) != nil {
			return false
		}
	}
	frames^[top^] = f
	top^ += 1
	return true
}

@(private = "file", require_results)
dump_put_prim_list :: #force_no_inline proc(
	$T: typeid, data: uintptr, n: int, stride: uintptr, depth: int,
	w: ^$W, buf0, p0, limit0: [^]u8, slop: int,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, empty: bool, count: u64) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_i64: proc "contextless" (p: [^]u8, val: i64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, int) #no_bounds_check {
	buf, p, limit := buf0, p0, limit0
	p, _ = open_container(p, false, false, u64(n))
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
