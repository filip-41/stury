// Partial stream state sync, open-container bounds checks, rollback, and `.Cut`-document fallback feed.
package model

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/core/tape"

@(private)
partial_fail_stream :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, trunc_sink: bool, err: Error) -> Partial_Result {
	at, keep := st.pieces.at, st.pieces.keep
	partial_rollback_stream(st, ps, trunc_sink)
	return {status = .Error, at = at, keep = keep, err = err}
}

@(private)
partial_rollback_stream :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, trunc_sink: bool) {
	h := &ps.refusing.loader
	if trunc_sink && st.sink != nil {
		if len(st.sink.entries) > ps.sink_from { resize(&st.sink.entries, ps.sink_from) }
		st.sink.truncated = .Sink_Saved_Trunc in ps.flags
	}
	if .Synced in ps.flags && st.opts.budget.memory > 0 {
		rebind_allocators(st.out, st.mv.ti, st.caller_alloc, ps.out_alloc)
	}
	// Detach open `.Slice`/`.Dynamic` targets and sync open `.Fixed_List` lengths in reverse frame order before
	// `stream_cleanup` and `free_value` run so there is never a double-free, UAF, or leaked fixed-list element.
	if .Use_Fallback not_in ps.flags && h.frames != nil {
		for i := h.sp - 1; i >= 1; i -= 1 {
			f := &h.frames[i]
			#partial switch f.kind {
			case .Slice:
				(^runtime.Raw_Slice)(f.target)^ = {}
			case .Dynamic:
				(^runtime.Raw_Dynamic_Array)(f.target)^ = {}
			case .Fixed_List:
				tn := &h.plan.nodes[f.node_idx]
				(^int)(uintptr(f.target) + tn.len_offset)^ = min(f.count, tn.count)
			}
		}
		partial_release_stream(ps)
	}
	error_destroy(h.first, ps.out_alloc)
	h.first = {}
	if .Use_Fallback in ps.flags || h.wrote_alloc {
		free_value(st.out, st.mv.ti, ps.out_alloc)
	} else {
		mem.zero(st.out, st.mv.ti.size)
	}
	tape.destroy(&st.pieces)
	ps.root_complete = {}
	ps.flags -= {.Synced}
	ps.flags += {.Failed}
}

@(private)
partial_clone_map_keys :: proc(h: ^Stream_Loader) -> bool {
	for i in 1 ..< h.sp {
		f := &h.frames[i]
		if f.kind == .Map && len(f.cur_key) > 0 && f.fflags & SF_KEY_OWNED == 0 {
			cl, cerr := strings.clone(f.cur_key, h.scratch)
			if cerr != nil { return false }
			f.cur_key = cl
			f.fflags |= SF_KEY_OWNED
		}
	}
	return true
}

@(private)
partial_check_open_bounds :: proc(h: ^Stream_Loader) {
	for i in 1 ..< h.sp {
		f := &h.frames[i]
		#partial switch f.kind {
		case .Array, .Fixed_List:
			tn := &h.plan.nodes[f.node_idx]
			if f.count > tn.count {
				_ = stream_fail_at_depth(h, i + 1, .Too_Many, f.open_at)
				if stream_stopped(h) { return }
			} else if f.rule_idx > 0 {
				leaf := &h.plan.leaves[f.rule_idx - 1]
				if u64(f.count) > leaf.max_items {
					_ = stream_emit_leaf_fails(h, i + 1, leaf, {.Too_Many}, false, f.open_at, nil)
					if stream_stopped(h) { return }
				}
			}
		case .Slice, .Dynamic:
			if f.rule_idx > 0 {
				leaf := &h.plan.leaves[f.rule_idx - 1]
				if u64(f.count) > leaf.max_items {
					_ = stream_emit_leaf_fails(h, i + 1, leaf, {.Too_Many}, false, f.open_at, nil)
					if stream_stopped(h) { return }
				}
			}
		case .Map:
			if f.rule_idx > 0 {
				leaf := &h.plan.leaves[f.rule_idx - 1]
				dangling := (i == h.sp - 1) && (f.fflags & SF_KEY_VALID != 0)
				eff := u64(f.count - int(dangling))
				if eff > leaf.max_members {
					_ = stream_emit_leaf_fails(h, i + 1, leaf, {.Too_Many}, true, f.open_at, nil)
					if stream_stopped(h) { return }
				}
			}
		}
	}
}

@(private = "file")
fields_set_clear_bit :: #force_inline proc "contextless" (bits: ^[2]u64, wide: []u64, fi: int) {
	if fi < 0 { return }
	if fi < 128 {
		bits[fi / 64] &~= u64(1) << uint(fi % 64)
	} else if w := (fi - 128) / 64; w < len(wide) {
		wide[w] &~= u64(1) << uint((fi - 128) % 64)
	}
}

@(private = "file")
partial_completed_bits :: proc(seen: Fields_Set, open_child_fi: int, dst_bits: ^[2]u64, dst_wide: ^[dynamic]u64) -> bool {
	dst_bits^ = seen.bits
	clear(dst_wide)
	if len(seen.wide) > 0 {
		if resize(dst_wide, len(seen.wide)) != nil { return false }
		copy(dst_wide[:], seen.wide)
	}
	fields_set_clear_bit(dst_bits, dst_wide[:], open_child_fi)
	return true
}

@(private)
partial_sync_stream_state :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, h: ^Stream_Loader, more: bool) -> bool {
	root_is_struct := st.mv.plan.nodes[st.mv.plan.root].kind == .Struct

	// Sync open frames into `out`.
	if more {
		for i in 1 ..< h.sp {
			f := &h.frames[i]
			#partial switch f.kind {
			case .Slice:
				(^runtime.Raw_Slice)(f.target)^ = {f.data, f.count}
			case .Dynamic:
				(^runtime.Raw_Dynamic_Array)(f.target)^ = {f.data, f.count, f.cap, h.allocator}
			case .Fixed_List:
				tn := &h.plan.nodes[f.node_idx]
				(^int)(uintptr(f.target) + tn.len_offset)^ = min(f.count, tn.count)
			case .Struct:
				if f.si.has_fields_set {
					open_fi := int(h.frames[i + 1].parent_fi) if (i + 1 < h.sp && h.frames[i + 1].kind != .Skipped) else -1
					fs := (^Fields_Set)(uintptr(f.target) + f.si.fields_set_offset)
					fs.bits = f.seen.bits
					wcopy: []u64
					if len(f.seen.wide) > 0 {
						werr: runtime.Allocator_Error
						wcopy, werr = make([]u64, len(f.seen.wide), h.allocator)
						if werr != nil { return false }
						copy(wcopy, f.seen.wide)
						fs.wide = wcopy
						h.wrote_alloc = true
					}
					fields_set_clear_bit(&fs.bits, wcopy, open_fi)
				}
			}
		}
	}

	if !root_is_struct {
		ps.root_complete = {}
		return true
	}

	// Capture root struct's completed `Fields_Set`.
	if h.sp >= 2 && h.frames[1].kind == .Struct {
		f := &h.frames[1]
		open_fi := int(h.frames[2].parent_fi) if (h.sp >= 3 && h.frames[2].kind != .Skipped) else -1
		if !partial_completed_bits(f.seen, open_fi, &ps.root_complete.bits, &ps.complete_wide) { return false }
		ps.root_complete.wide = ps.complete_wide[:] if len(ps.complete_wide) > 0 else nil
	} else if h.sp == 1 && .Root_Closed not_in ps.flags && h.frames[1].kind == .Struct {
		// Root struct just closed on this feed.
		f := &h.frames[1]
		if !partial_completed_bits(f.seen, -1, &ps.root_complete.bits, &ps.complete_wide) {
			if len(f.seen.wide) > 0 { delete(f.seen.wide, h.scratch); f.seen.wide = nil }
			return false
		}
		if len(f.seen.wide) > 0 {
			delete(f.seen.wide, h.scratch)
			f.seen.wide = nil
		}
		ps.root_complete.wide = ps.complete_wide[:] if len(ps.complete_wide) > 0 else nil
		ps.flags += {.Root_Closed}
	}
	return true
}

@(private)
partial_feed_fallback :: proc(
	st: ^Partial_Stream_Core,
	ps: ^Partial_State,
	src: []u8,
	from: u64,
	last: bool,
	walk_opts: $WOpts,
	$build_pieces: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Partial_Result {
	if _, werr := tape.piece_window(&st.pieces, src); werr != nil {
		return partial_fail_fallback(st, ps, true, werr)
	}

	b_opts := walk_opts
	b_opts.dups = ps.policy
	b_opts.pieces = &st.pieces
	b_opts.scratch = ps.scr_alloc

	doc, berr := build_pieces(src, b_opts, ps.scr_alloc)
	if berr != nil {
		return partial_fail_fallback(st, ps, true, map_build_fault(berr, st.sink))
	}
	defer tape.destroy(&doc)

	// Clear previous partial snapshot from `out` and reset sink slice before decoding the updated snapshot.
	free_value(st.out, st.mv.ti, st.caller_alloc)
	if st.sink != nil {
		if len(st.sink.entries) > ps.sink_from { resize(&st.sink.entries, ps.sink_from) }
		st.sink.truncated = .Sink_Saved_Trunc in ps.flags
	}
	ps.root_complete = {}
	clear(&ps.complete_wide)

	if st.pieces.more && len(doc.nodes) == 0 {
		return {status = .Partial, at = st.pieces.at, keep = st.pieces.keep, open = st.pieces.open}
	}
	if len(doc.nodes) == 0 {
		return partial_fail_fallback(st, ps, true, Model_Error{kind = .Bad_Option, want = {text = "document"}})
	}

	open_depth, dangling_at := 0, st.pieces.at
	if st.pieces.more {
		open_depth, dangling_at = piece_open_dangling(&st.pieces, ps.format, tape.piece_src(src, from), st.pieces.at)
	}

	sc: Scratch_Scope
	sp := (^Scratch_Scope)(rawptr(&sc))
	scratch_begin(sp, st.opts, st.caller_alloc)
	defer scratch_end(sp)
	room: [SCRATCH_ROOM]u8 = ---
	scratch_room(sp, room[:])

	root_open := st.pieces.more && open_depth > 0
	complete_tmp: Fields_Set
	err := load_partial_doc_raw(
		st.mv.plan, st.mv.judging, &doc, st.pieces.open, open_depth if root_open else 0, dangling_at, root_open,
		!st.pieces.more && ps.policy == .Refuse, st.out, st.mv.ti, st.sink, st.opts, ps.policy, sp, st.caller_alloc,
		&complete_tmp, sp.scratch,
	)
	if err != nil {
		return partial_fail_fallback(st, ps, false, err)
	}

	ps.root_complete.bits = complete_tmp.bits
	if len(complete_tmp.wide) > 0 {
		if resize(&ps.complete_wide, len(complete_tmp.wide)) != nil {
			return partial_fail_fallback(st, ps, false, runtime.Allocator_Error.Out_Of_Memory)
		}
		copy(ps.complete_wide[:], complete_tmp.wide)
		ps.root_complete.wide = ps.complete_wide[:]
	}

	if st.pieces.more {
		return {
			status   = .Partial,
			at       = st.pieces.at,
			keep     = st.pieces.keep,
			open     = st.pieces.open,
			complete = ps.root_complete,
		}
	}

	at, keep := st.pieces.at, st.pieces.keep
	tape.destroy(&st.pieces)
	ps.flags += {.Finished}
	return {
		status   = .Complete,
		at       = at,
		keep     = keep,
		open     = nil,
		complete = ps.root_complete,
	}
}

@(private = "file")
partial_fail_fallback :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, trunc_sink: bool, err: Error) -> Partial_Result {
	at, keep := st.pieces.at, st.pieces.keep
	if trunc_sink && st.sink != nil {
		if len(st.sink.entries) > ps.sink_from { resize(&st.sink.entries, ps.sink_from) }
		st.sink.truncated = .Sink_Saved_Trunc in ps.flags
	}
	free_value(st.out, st.mv.ti, st.caller_alloc)
	tape.destroy(&st.pieces)
	ps.root_complete = {}
	ps.flags += {.Failed}
	return {status = .Error, at = at, keep = keep, err = err}
}
