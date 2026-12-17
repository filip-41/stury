// Format-agnostic direct model dumper types, entry points, and frame helpers.
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(private)
DUMP_INLINE_FRAMES :: 32

@(private)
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

// Fast-key strategy for `dump_direct_raw`.
@(private)
Fast_Key_Mode :: enum u8 {
	None,    // Always emit struct member names via `put_member_key`.
	Wire,    // Copy clean raw ASCII wire names from `plan.wire_keys` via `put_fast_key` (CBOR, MessagePack).
	Encoded, // Lazily build a format-specific pre-encoded slab via `key_encode` into `plan.encoded_keys` (JSON).
}

// Format-agnostic direct model dumper. Walks `v` described by `mv` and emits wire bytes via compile-time
// `$` emitter callbacks matching `typed.marshal_direct`'s buffer contract. Returns `true` on success;
// on failure writes the error to `err_out^` and returns `false` (avoiding 88-byte `Error` copies on the hot path).
// Pass `$NEEDS_COUNT = true` for definite-length binary formats (CBOR Preferred/Deterministic, MessagePack), `false` otherwise.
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
	$KEY_MODE: Fast_Key_Mode,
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
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
	key_encode: Key_Encoder = nil,
) -> bool {
	USE_PREENCODED_KEYS :: KEY_MODE != .None
	USE_ENCODED_SLAB :: KEY_MODE == .Encoded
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
	keys_ptr: [^]u8
	when USE_ENCODED_SLAB {
		keys_ptr = intrinsics.atomic_load_explicit(&plan.encoded_keys_ptr, .Acquire)
		if intrinsics.expect(keys_ptr == nil, false) {
			keys_ptr = build_encoded_keys(plan, key_encode)
			if keys_ptr == nil {
				return dump_direct_loop_features(
					plan, v, opts, sink, allocator, w, err_out, nil,
					SLOP, false, false, NEEDS_COUNT,
					buf_state, sync_cursor, grow, has_err,
					put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
					put_string_inline, put_string_sync,
					open_container, close_container, put_sep, put_fast_key, put_member_key,
				)
			}
		}
	} else when USE_PREENCODED_KEYS {
		_ = key_encode
		keys_ptr = raw_data(plan.wire_keys)
	} else {
		_ = key_encode
	}
	when SPLIT_FAST {
		need_omit := plan.has_dump_omit || (plan.has_optional && (opts.exclude_none || opts.exclude_unset || opts.exclude_defaults))
		need_secret := opts.redact && plan.has_secrets
		need_paths := len(opts.redact_paths) > 0
		if !need_omit && !need_secret && !need_paths && !plan.has_capture {
			return dump_direct_loop(
				plan, v, opts, sink, allocator, w, err_out, keys_ptr,
				SLOP, USE_PREENCODED_KEYS, USE_ENCODED_SLAB, false, NEEDS_COUNT,
				buf_state, sync_cursor, grow, has_err,
				put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
				put_string_inline, put_string_sync,
				open_container, close_container, put_sep, put_fast_key, put_member_key,
			)
		}
	}
	return dump_direct_loop_features(
		plan, v, opts, sink, allocator, w, err_out, keys_ptr,
		SLOP, USE_PREENCODED_KEYS, USE_ENCODED_SLAB, NEEDS_COUNT,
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
	keys_ptr: [^]u8,
	$SLOP: int,
	$USE_PREENCODED_KEYS: bool,
	$USE_ENCODED_SLAB: bool,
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
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_fast_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> bool {
	return dump_direct_loop(
		plan, v, opts, sink, allocator, w, err_out, keys_ptr,
		SLOP, USE_PREENCODED_KEYS, USE_ENCODED_SLAB, true, NEEDS_COUNT,
		buf_state, sync_cursor, grow, has_err,
		put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_fast_key, put_member_key,
	)
}

@(private, require_results)
dump_struct_frame :: #force_inline proc "contextless" (
	si: ^Struct_Info, at: uintptr, p: [^]u8, rel_count: u8, count: u64,
	exclude_opt, redact: bool,
	$HAS_FEATURES: bool,
	$USE_ENCODED_SLAB: bool,
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32),
) -> ([^]u8, Dump_Frame) #no_bounds_check {
	np, init_aux := open_container(p, true, count, false)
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
		df        = raw_data(si.encoded_fields) when USE_ENCODED_SLAB else raw_data(si.dump_fields),
		aux       = init_aux,
		mode      = .Struct,
		flags     = sflags,
		rel_count = rel_count,
	}
}

@(private, require_results)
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
