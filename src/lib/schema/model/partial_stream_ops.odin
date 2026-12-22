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

// Fails and rolls back an active `Partial_Stream_Core` on an adapter-level option error.
@(require_results)
partial_fail :: proc(st: ^Partial_Stream_Core, err: Error) -> Partial_Result {
	if st == nil || st.state == nil {
		return {status = .Error, err = err}
	}
	ps := st.state
	if ps.flags & {.Finished, .Failed} != {} {
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = err}
	}
	return partial_fail_stream(st, ps, true, err)
}

@(private)
partial_detach_frames :: proc(h: ^Stream_Loader, write_target: bool) {
	if !write_target {
		for i in 1 ..< h.sp {
			f := &h.frames[i]
			if f.kind == .Slice || f.kind == .Dynamic { f.data = nil } else if f.kind == .Fixed_List { f.target = nil }
		}
		return
	}
	for i := h.sp - 1; i >= 1; i -= 1 {
		f := &h.frames[i]
		#partial switch f.kind {
		case .Slice:      (^runtime.Raw_Slice)(f.target)^ = {}
		case .Dynamic:    (^runtime.Raw_Dynamic_Array)(f.target)^ = {}
		case .Fixed_List: tn := &h.plan.nodes[f.node_idx]; (^int)(uintptr(f.target) + tn.len_offset)^ = min(f.count, tn.count)
		}
	}
}

@(private)
partial_rollback_stream :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, trunc_sink: bool) {
	h := &ps.refusing.loader
	if trunc_sink { restore_sink(st.sink, ps.sink_from, .Sink_Saved_Trunc in ps.flags) }
	if .Synced in ps.flags && st.opts.budget.memory > 0 {
		rebind_allocators(st.out, st.mv.ti, st.caller_alloc, ps.out_alloc)
	}
	// Detach open `.Slice`/`.Dynamic` targets and sync open `.Fixed_List` lengths in reverse frame order before
	// `stream_cleanup` and `free_value` run so there is never a double-free, UAF, or leaked fixed-list element.
	if .Use_Fallback not_in ps.flags && h.frames != nil {
		partial_detach_frames(h, true)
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
		case .Array, .Fixed_List, .Slice, .Dynamic:
			if (f.kind == .Array || f.kind == .Fixed_List) && f.count > h.plan.nodes[f.node_idx].count {
				_ = stream_fail_at_depth(h, i + 1, .Too_Many, f.open_at)
				if stream_stopped(h) { return }
			} else if f.rule_idx > 0 {
				if leaf := &h.plan.leaves[f.rule_idx - 1]; u64(f.count) > leaf.max_items {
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
copy_seen_clear :: proc(seen: Fields_Set, open_fi: int, dst_bits: ^[2]u64, dst_wide: ^[dynamic]u64) -> bool {
	dst_bits^ = seen.bits; clear(dst_wide)
	if len(seen.wide) > 0 {
		if resize(dst_wide, len(seen.wide)) != nil { return false }
		copy(dst_wide[:], seen.wide)
	}
	fields_set_clear_bit(dst_bits, dst_wide[:], open_fi)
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
					wa, werr := fields_set_copy(fs, f.seen, h.allocator)
					if werr != nil { return false }
					if wa { h.wrote_alloc = true }
					fields_set_clear_bit(&fs.bits, fs.wide, open_fi)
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
		open_fi := int(h.frames[2].parent_fi) if (h.sp >= 3 && h.frames[2].kind != .Skipped) else -1
		if !copy_seen_clear(h.frames[1].seen, open_fi, &ps.root_complete.bits, &ps.complete_wide) { return false }
		ps.root_complete.wide = ps.complete_wide[:] if len(ps.complete_wide) > 0 else nil
	} else if h.sp == 1 && .Root_Closed not_in ps.flags && h.frames[1].kind == .Struct {
		// Root struct just closed on this feed.
		ok := copy_seen_clear(h.frames[1].seen, -1, &ps.root_complete.bits, &ps.complete_wide)
		stream_free_root_wide(h)
		if !ok { return false }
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
		if _, is_oom := berr.(runtime.Allocator_Error); is_oom && st.opts.budget.memory > 0 {
			return partial_fail_fallback(st, ps, true, stream_oom_error(&ps.rb, st.opts.budget.memory))
		}
		return partial_fail_fallback(st, ps, true, map_build_fault(berr, st.sink))
	}
	defer tape.destroy(&doc)

	// Rebind previous snapshot back onto the stream's memory budget before freeing it.
	if .Synced in ps.flags {
		if st.opts.budget.memory > 0 { rebind_allocators(st.out, st.mv.ti, st.caller_alloc, ps.out_alloc) }
		ps.flags -= {.Synced}
	}
	free_value(st.out, st.mv.ti, ps.out_alloc)
	restore_sink(st.sink, ps.sink_from, .Sink_Saved_Trunc in ps.flags)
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
		open_depth, dangling_at = piece_open_dangling(&st.pieces, ps.format, tape.piece_src(src, from))
	}

	sc := Scratch_Scope{out = ps.out_alloc, scratch = ps.scr_alloc}
	room: [SCRATCH_ROOM]u8 = ---; scratch_room(&sc, room[:])

	root_open := st.pieces.more && open_depth > 0
	complete_tmp: Fields_Set
	err := run_partial_doc_raw(
		st.mv.plan, st.mv.judging, &doc, st.pieces.open, open_depth if root_open else 0, dangling_at, root_open,
		!st.pieces.more && ps.policy == .Refuse, st.out, st.mv.ti, st.sink, st.opts, ps.policy, &sc, st.caller_alloc,
		&complete_tmp, sc.scratch,
	)
	if err != nil {
		if _, is_oom := err.(runtime.Allocator_Error); is_oom && st.opts.budget.memory > 0 {
			err = stream_oom_error(&ps.rb, st.opts.budget.memory)
		}
		return partial_fail_fallback(st, ps, false, err)
	}

	ps.root_complete.bits = complete_tmp.bits
	if len(complete_tmp.wide) > 0 {
		if resize(&ps.complete_wide, len(complete_tmp.wide)) != nil {
			return partial_fail_fallback(st, ps, false, stream_oom_error(&ps.rb, st.opts.budget.memory))
		}
		copy(ps.complete_wide[:], complete_tmp.wide)
		ps.root_complete.wide = ps.complete_wide[:]
	}

	if st.pieces.more {
		ps.flags += {.Synced}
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
	ps.flags -= {.Synced}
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
	if trunc_sink { restore_sink(st.sink, ps.sink_from, .Sink_Saved_Trunc in ps.flags) }
	if .Synced in ps.flags && st.opts.budget.memory > 0 {
		rebind_allocators(st.out, st.mv.ti, st.caller_alloc, ps.out_alloc)
	}
	free_value(st.out, st.mv.ti, ps.out_alloc)
	tape.destroy(&st.pieces)
	ps.root_complete = {}
	ps.flags -= {.Synced}
	ps.flags += {.Failed}
	return {status = .Error, at = at, keep = keep, err = err}
}
