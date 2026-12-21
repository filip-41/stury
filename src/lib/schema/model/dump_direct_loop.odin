// `typed` is referenced only inside polymorphic `dump_direct_loop`.
#+vet !unused-imports
// Hot direct dump loop: register-cached `(buf, p, limit)`, inline frame stack, and lazy scratch.
package model

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Hot direct dump loop. Keeps `cur` in registers (never takes `&cur` on the hot path) and
// enters root structs directly at `top = 0` without pushing a `.Root` frame.
@(private, require_results)
dump_direct_loop :: #force_inline proc(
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
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> (np: [^]u8, init_aux: u32),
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
		nb, np, nl, ok := typed.direct_put_str(w, buf, p, limit, s, SLOP, false, put_string_inline, put_string_sync, grow)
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
	struct_open_count :: #force_inline proc(
		plan: ^Type_Plan, si: ^Struct_Info, at: uintptr, opts: Dump_Opts,
		exclude_opt: bool, scr: ^^Dump_Scratch, allocator: runtime.Allocator,
	) -> (u64, bool, runtime.Allocator_Error) #no_bounds_check {
		when NEEDS_COUNT {
			when HAS_FEATURES {
				cnt, err := dump_count_struct_fields(plan, si, at, opts, exclude_opt, false, scr, allocator)
				if err != nil {
					return 0, false, err
				}
				return cnt, cnt == 0, nil
			} else {
				cnt := u64(len(si.dump_fields) - 1)
				return cnt, cnt == 0, nil
			}
		} else {
			return 0, false, nil
		}
	}

	when USE_PREENCODED_KEYS {
		keys := keys_ptr
	} else {
		_ = keys_ptr
	}
	has_keys := keys_ptr != nil
	exclude_opt := false
	when HAS_FEATURES {
		redact_mask := resolve_redact_mask(opts.redact_mask)
		has_redact_paths := len(opts.redact_paths) > 0
		exclude_opt = exclude_any(opts)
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
	when HAS_FEATURES {
		if has_redact_paths && redact_pointer_matches("", opts.redact_paths) {
			if buf, p, limit, ok = emit_str(w, buf, p, limit, redact_mask, err_out); !ok {
				return false
			}
			sync_cursor(w, buf, p)
			return true
		}
	}

	root_tn := &nodes[plan.root]
	cur: Dump_Frame
	if intrinsics.expect(root_tn.kind == .Struct, true) {
		if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
			return true
		}
		si := &structs[root_tn.struct_idx]
		cnt, empty, cerr := struct_open_count(plan, si, uintptr(v), opts, exclude_opt, &scr, allocator)
		if cerr != nil {
			return fail(w, buf, p, err_out, cerr)
		}
		if empty {
			p, _ = open_container(p, true, 0, true)
			sync_cursor(w, buf, p)
			return true
		}
		p, cur = dump_struct_frame(si, uintptr(v), p, 0, cnt, exclude_opt, opts.redact, has_keys, HAS_FEATURES, USE_ENCODED_SLAB, open_container)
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
					if .Check_Omit in cur.flags {
						omitted, oerr := dump_field_omitted_fast(plan, cur.si, df, rawptr(cur.at), opts, &scr, allocator)
						if oerr != nil {
							return fail(w, buf, p, err_out, oerr)
						}
						if omitted {
							continue
						}
					}
				}
				if buf, p, limit, stop = grow_or_err(w, buf, p, limit); stop {
					return true
				}
				when USE_PREENCODED_KEYS && HAS_FEATURES {
					if ks := int(df.key_size); keys != nil && ks != 0 {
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
							cap_entries, cok := dump_open_map_entries(&scr, plan, &nodes[cur.si.capture_node], rawptr(cur.at + cur.si.capture_offset), opts, allocator, cur.rel_count, err_out)
							if !cok {
								sync_cursor(w, buf, p)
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
								cnt, empty, cerr := struct_open_count(plan, cur.si, next_at, opts, exclude_opt, &scr, allocator)
								if cerr != nil {
									return fail(w, buf, p, err_out, cerr)
								}
								if empty {
									p, _ = open_container(p, true, 0, true)
									if has_err(w) {
										sync_cursor(w, buf, p)
										return true
									}
									continue
								}
								init_aux: u32
								p, init_aux = open_container(p, true, cnt, false)
								cur.at = next_at
								when USE_ENCODED_SLAB && HAS_FEATURES {
									cur.df = raw_data(cur.si.encoded_fields) if has_keys else raw_data(cur.si.dump_fields)
								} else {
									cur.df = raw_data(cur.si.encoded_fields) when USE_ENCODED_SLAB else raw_data(cur.si.dump_fields)
								}
								cur.aux = init_aux
								continue next
							}
						} else {
							up.idx += 1
							aux_one := u32(1)
							grew: bool
							buf, p, limit, grew = put_sep(w, buf, p, limit, &aux_one, top)
							if grew && has_err(w) {
								sync_cursor(w, buf, p)
								return true
							}
							init_aux: u32
							p, init_aux = open_container(p, true, 0, false)
							cur.at = up.at
							when USE_ENCODED_SLAB && HAS_FEATURES {
								cur.df = raw_data(cur.si.encoded_fields) if has_keys else raw_data(cur.si.dump_fields)
							} else {
								cur.df = raw_data(cur.si.encoded_fields) when USE_ENCODED_SLAB else raw_data(cur.si.dump_fields)
							}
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
			if cur.mode != .Root && top + 1 >= DUMP_DEPTH_LIMIT {
				return fail(w, buf, p, err_out, tape.Error(tape.Exceeded{kind = .Depth}))
			}
			si := &structs[nodes[vf_node].struct_idx]
			cnt, empty, cerr := struct_open_count(plan, si, va, opts, exclude_opt, &scr, allocator)
			if cerr != nil {
				return fail(w, buf, p, err_out, cerr)
			}
			if empty {
				p, _ = open_container(p, true, 0, true)
				continue next
			}
			if cur.mode != .Root && !dump_push_frame(&frames, &top, &cap_frames, cur, allocator) {
				return fail(w, buf, p, err_out, runtime.Allocator_Error.Out_Of_Memory)
			}
			p, cur = dump_struct_frame(si, va, p, 0, cnt, exclude_opt, opts.redact, has_keys, HAS_FEATURES, USE_ENCODED_SLAB, open_container)
			continue next
		}

		// Cold path: unwrap wrappers (`.Maybe`, `.Ptr`, `.Union`, `.Custom`), then emit containers or rare scalars.
		ret_val, done: bool
		cur, buf, p, limit, ret_val, done = dump_direct_cold_value(
			plan, opts, sink, allocator, w, err_out,
			vf_kind, vf_node, va, cur, &frames, &top, &cap_frames, &scr,
			buf, p, limit, exclude_opt, has_redact_paths when HAS_FEATURES else false, has_keys,
			SLOP, USE_ENCODED_SLAB, HAS_FEATURES, NEEDS_COUNT,
			sync_cursor, grow, has_err,
			put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
			put_string_inline, put_string_sync,
			open_container, close_container, put_sep, put_member_key,
		)
		if done {
			return ret_val
		}
	}
}
