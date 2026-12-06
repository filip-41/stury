// Resumable incremental `Partial_Stream` lifecycle, streaming/fallback feed, state sync, and rollback.
package model

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(private)
Partial_State :: struct {
	rb:               hook.Read_Budget,
	mb:               hook.Memory_Budget,
	out_alloc:        runtime.Allocator,
	scr_alloc:        runtime.Allocator,
	frames:           [STREAM_INLINE_FRAMES]Stream_Frame,
	spill_buf:        [256]u8,
	re_spill:         regex.Spill_Arena,
	memo:             hook.Expected_Memo,
	ok_room:          [hook.OPEN_KEYS_INLINE]hook.Open_Key,
	refusing:         Refusing_Loader,
	regs:             hook.Regs,
	root_complete:    Fields_Set,
	complete_wide:    [dynamic]u64,
	sink_from:        int,
	sink_saved_trunc: bool,
	format:           ^tape.Format,
	policy:           tape.Duplicates,
	started:          bool,
	finished:         bool,
	failed:           bool,
	use_fallback:     bool,
	synced:           bool,
	root_closed:      bool,
	open_keys_ready:  bool,
}

// Initializes `st` to incrementally decode into `out` under compiled model `m`.
// Zeroes `out^` immediately. Release with `partial_destroy` (or `model.destroy`).
@(require_results)
partial_init :: proc(
	st: ^Partial_Stream($T), m: ^Model(T), out: ^T,
	sink: ^Sink = nil, opts := Load_Opts{}, allocator := context.allocator,
) -> Error {
	if st == nil || m == nil || out == nil || len(m.plan.nodes) == 0 {
		return Model_Error{kind = .Bad_Option, want = {text = "target"}}
	}
	if opts.dups == .All {
		return Model_Error{kind = .Bad_Option, want = {text = "dups"}}
	}
	st^ = {}
	mem.zero(out, size_of(T))

	state_alloc := opts.scratch if opts.scratch.procedure != nil else allocator
	ps, aerr := new(Partial_State, state_alloc)
	if aerr != nil || ps == nil {
		return runtime.Allocator_Error.Out_Of_Memory
	}
	ps.sink_from = len(sink.entries) if sink != nil else 0
	ps.sink_saved_trunc = sink.truncated if sink != nil else false
	ps.complete_wide.allocator = state_alloc

	st.core = {
		mv           = model_view(m),
		out          = rawptr(out),
		sink         = sink,
		opts         = opts,
		caller_alloc = allocator,
		state        = ps,
	}
	return nil
}

// Releases all internal resources owned by `st` without touching `out` (which remains owned by the caller on
// `.Partial` or `.Complete`, and was already rolled back on `.Error`). Safe on zero-initialized streams and safe
// even if the caller already freed `out` before destroying `st`.
partial_destroy :: proc(st: ^Partial_Stream($T)) {
	if st == nil { return }
	partial_destroy_core(&st.core)
	st^ = {}
}

@(private)
partial_destroy_core :: proc(st: ^Partial_Stream_Core) {
	ps := st.state
	if ps == nil {
		tape.destroy(&st.pieces)
		return
	}
	state_alloc := st.opts.scratch if st.opts.scratch.procedure != nil else st.caller_alloc

	if ps.started && !ps.use_fallback && !ps.finished && !ps.failed {
		h := &ps.refusing.loader
		if ps.synced {
			// Open `.Slice`/`.Dynamic` frames already transferred ownership of `f.data` to `f.target` on pause,
			// and open `.Fixed_List` frames already synced their lengths into `f.target` on pause. Clear `f.data`
			// and `f.target` so `stream_cleanup` neither double-frees nor writes through a potentially-freed `out`.
			for i in 1 ..< h.sp {
				f := &h.frames[i]
				if f.kind == .Slice || f.kind == .Dynamic {
					f.data = nil
				} else if f.kind == .Fixed_List {
					f.target = nil
				}
			}
		}
		partial_release_stream(ps)
	} else if ps.started && !ps.use_fallback && ps.open_keys_ready {
		hook.open_keys_destroy(&ps.refusing.open_keys)
		ps.open_keys_ready = false
	}

	tape.destroy(&st.pieces)
	delete(ps.complete_wide)
	free(ps, state_alloc)
	st.state = nil
}

@(private)
partial_release_stream :: proc(ps: ^Partial_State) {
	h := &ps.refusing.loader
	if h.frames != nil {
		if h.sp == 1 && h.keep_root_wide && h.frames[1].kind == .Struct && len(h.frames[1].seen.wide) > 0 {
			delete(h.frames[1].seen.wide, h.scratch)
			h.frames[1].seen.wide = nil
		}
		if h.sp > 1 || h.frames != h.home || h.rep_ready || (h.re_ready && h.re_spill.spilled) {
			stream_cleanup(h)
		}
	}
	if ps.open_keys_ready {
		hook.open_keys_destroy(&ps.refusing.open_keys)
		ps.open_keys_ready = false
	}
}

// Drives one piece window `(src, from, last)` through `st` using either streaming hook `$H` or `.Cut` document fallback.
@(require_results)
partial_feed_one :: proc(
	st: ^Partial_Stream_Core,
	src: []u8,
	from: u64,
	last: bool,
	format: ^tape.Format,
	walk_opts: $WOpts,
	$H: typeid,
	$piece_walk: proc(src: []u8, opts: WOpts, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$build_pieces: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Partial_Result {
	if st == nil || st.state == nil || st.mv.plan == nil || st.out == nil || format == nil {
		return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "stream"}}}
	}
	ps := st.state
	if ps.finished || ps.failed {
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = Model_Error{kind = .Bad_Option, want = {text = "stream"}}}
	}

	if !ps.started {
		policy, ok := resolve_dups(st.opts.dups, format)
		if !ok {
			ps.failed = true
			return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "dups"}}}
		}
		ps.format = format
		ps.policy = policy
		ps.use_fallback = !st.mv.plan.can_stream || policy == .Group || policy == .Last || (policy == .First && plan_needs_fallback_non_refuse(st.mv.plan))
		partial_start_state(st, ps, format, policy, H)
		ps.started = true
	} else if ps.format != format {
		partial_rollback_stream(st, ps, true)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = Model_Error{kind = .Bad_Option, want = {text = "format"}}}
	}

	st.pieces.from = from
	st.pieces.last = last

	if ps.use_fallback {
		return partial_feed_fallback(st, ps, src, from, last, walk_opts, build_pieces)
	}
	return partial_feed_stream(st, ps, src, from, last, walk_opts, H, piece_walk, build_pieces)
}

@(private)
plan_needs_fallback_non_refuse :: proc(plan: ^Type_Plan) -> bool {
	for &tn in plan.nodes {
		if tn.kind == .Map { return true }
	}
	for &si in plan.structs {
		if si.forbid_extra { return true }
	}
	return false
}

@(private)
partial_start_state :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, format: ^tape.Format, policy: tape.Duplicates, $H: typeid) {
	if ps.use_fallback {
		ps.out_alloc = st.caller_alloc
		ps.scr_alloc = st.opts.scratch if st.opts.scratch.procedure != nil else st.caller_alloc
		st.pieces.allocator = ps.scr_alloc
		st.pieces.so_far = true
		return
	}

	out_alloc := st.caller_alloc
	scr_alloc := st.opts.scratch if st.opts.scratch.procedure != nil else st.caller_alloc
	if st.opts.budget.memory > 0 {
		t_opts := tape.Options{budget = st.opts.budget, scratch = st.opts.scratch}
		out_alloc = hook.read_budget(&ps.rb, t_opts, st.caller_alloc)
		scr_alloc = hook.scratch(t_opts, out_alloc, &ps.mb)
	}
	ps.out_alloc = out_alloc
	ps.scr_alloc = scr_alloc
	st.pieces.allocator = scr_alloc
	st.pieces.so_far = false

	regex.spill_arena_init(&ps.re_spill, ps.spill_buf[:], scr_alloc)
	h := &ps.refusing.loader
	h.frames = raw_data(ps.frames[:])
	h.home = raw_data(ps.frames[:])
	h.sp = 1
	h.room = STREAM_INLINE_FRAMES
	h.plan = st.mv.plan
	h.format = format
	h.sink = st.sink
	h.validators = st.opts.validators
	h.policy = policy
	h.first.kind, h.first.owned, h.fail_count = .None, false, 0
	root_is_struct := st.mv.plan.nodes[st.mv.plan.root].kind == .Struct
	h.oom, h.fallback, h.wrote_alloc, h.re_ready, h.rep_ready, h.keep_root_wide, h.has_val = false, false, false, false, false, root_is_struct, st.mv.plan.has_validators
	budget_init(&h.budget, st.opts.budget)
	h.re_spill = &ps.re_spill
	h.allocator = out_alloc
	h.scratch = scr_alloc
	h.ctx = context
	h.ctx.allocator = out_alloc
	ps.frames[0].kind = .Root
	ps.frames[1].kind = .Root
	h.expected = &ps.memo

	when H == Partial_Refusing_Hook {
		ps.refusing.expected = &ps.memo
		hook.open_keys_init(&ps.refusing.open_keys, ps.ok_room[:], nil, format, scr_alloc, &h.ctx)
		ps.refusing.saved_b, ps.refusing.done_saved_b, ps.refusing.passing, ps.refusing.done_sp, ps.refusing.mode = 0, 0, 0, 0, .Active
		ps.open_keys_ready = true
	}

	ps.regs = {STREAM_NO_LIMIT, u64(uintptr(&st.mv.plan.root_field) + size_of(Stream_Field)), u64(uintptr(st.out))}
}

@(private)
partial_feed_stream :: proc(
	st: ^Partial_Stream_Core,
	ps: ^Partial_State,
	src: []u8,
	from: u64,
	last: bool,
	walk_opts: $WOpts,
	$H: typeid,
	$piece_walk: proc(src: []u8, opts: WOpts, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$build_pieces: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Partial_Result {
	if _, werr := tape.piece_window(&st.pieces, src); werr != nil {
		partial_rollback_stream(st, ps, true)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = werr}
	}

	text := tape.piece_src(src, from)
	h := &ps.refusing.loader
	h.base = raw_data(text)
	h.src_len = u64(len(text))
	h.ctx = context
	h.ctx.allocator = ps.out_alloc
	when H == Partial_Refusing_Hook {
		ps.refusing.open_keys.src = text
	}

	if ps.synced {
		// Rebind `st.out` back onto the stream's memory budget before resuming mutations.
		if st.opts.budget.memory > 0 {
			rebind_allocators(st.out, st.mv.ti, st.caller_alloc, ps.out_alloc)
		}
		// Clear any synced wide `Fields_Set` allocations on open structs before resuming so `stream_close` never leaks them.
		for i in 1 ..< h.sp {
			f := &h.frames[i]
			if f.kind == .Struct && f.si.has_fields_set {
				fs := (^Fields_Set)(uintptr(f.target) + f.si.fields_set_offset)
				if len(fs.wide) > 0 {
					delete(fs.wide, h.allocator)
					fs.wide = nil
				}
			}
		}
		ps.synced = false
	}

	hk: H
	when H == Partial_Refusing_Hook {
		hk.loader = &ps.refusing
	} else {
		hk.loader = h
	}

	_, walk_err, _ := piece_walk(src, walk_opts, &hk, &ps.regs, ps.scr_alloc, &h.ctx)

	if h.fallback {
		// Rare mid-stream fallback (e.g. pointer chain depth >= 31): only possible to re-read if `from == 0`.
		partial_rollback_stream(st, ps, true)
		if from == 0 {
			ps.failed = false
			ps.use_fallback = true
			partial_start_state(st, ps, ps.format, ps.policy, H)
			st.pieces.from = from
			st.pieces.last = last
			return partial_feed_fallback(st, ps, src, from, last, walk_opts, build_pieces)
		}
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = Model_Error{kind = .Unsupported, want = {text = "fallback"}}}
	}

	when H == Partial_Refusing_Hook {
		if walk_err != nil || !st.pieces.more {
			hook.open_keys_finish(&ps.refusing.open_keys)
		} else {
			hook.open_keys_check_open(&ps.refusing.open_keys)
		}
		dup_at, dup_err := ps.refusing.open_keys.repeat, ps.refusing.open_keys.refused
		if dup_err != nil {
			partial_rollback_stream(st, ps, true)
			return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory)}
		}
		if dup_at != hook.NO_REPEAT {
			if f, is_f := walk_err.(tape.Fault); walk_err == nil || (is_f && f.at > dup_at) {
				partial_rollback_stream(st, ps, true)
				if st.sink != nil { _ = sink_push(st.sink, .Duplicate_Key, dup_at, nil) }
				return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = Model_Error{kind = .Duplicate_Key, at = dup_at}}
			}
		}
	}

	if walk_err != nil {
		partial_rollback_stream(st, ps, true)
		if _, is_oom := walk_err.(runtime.Allocator_Error); is_oom && st.opts.budget.memory > 0 {
			return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory)}
		}
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = walk_err}
	}

	if st.pieces.more && h.first.kind == .None && !h.oom && h.budget.exceeded.kind == .None {
		partial_check_open_bounds(h)
	}

	if st.sink != nil && len(st.sink.entries) - ps.sink_from > 1 {
		order_sink(st.sink, ps.sink_from)
	}
	if h.budget.exceeded.kind != .None {
		exc := h.budget.exceeded
		partial_rollback_stream(st, ps, false)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = tape.Error(exc)}
	}
	if h.oom {
		partial_rollback_stream(st, ps, false)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory)}
	}
	if h.first.kind != .None {
		first_err := h.first
		h.first = {}
		partial_rollback_stream(st, ps, false)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = first_err}
	}

	// Capture completed fields and sync open containers into `out`.
	if !partial_sync_stream_state(st, ps, h, st.pieces.more) {
		partial_rollback_stream(st, ps, false)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory)}
	}

	if st.pieces.more {
		// Clone any unowned open `Map.cur_key` into `h.scratch` before the caller's window advances.
		if !partial_clone_map_keys(h) {
			partial_rollback_stream(st, ps, false)
			return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory)}
		}
		// Pin `p.keep` to the earliest open key held by `Open_Keys` so key bytes stay available when open objects close.
		when H == Partial_Refusing_Hook {
			ok_ref := &ps.refusing.open_keys
			for i in 0 ..< ok_ref.n {
				kt := ok_ref.room[i].key
				lo := kt.lo
				if ok_ref.format != nil && ok_ref.format.bounds != nil {
					head, _ := ok_ref.format.bounds(ok_ref.src, kt)
					lo -= min(lo, u64(head))
				}
				st.pieces.keep = min(st.pieces.keep, lo)
			}
		}
		ps.synced = true
		return {
			status   = .Partial,
			at       = st.pieces.at,
			keep     = st.pieces.keep,
			open     = st.pieces.open,
			complete = ps.root_complete,
		}
	}

	// Root closed and `last == true` tail validated cleanly.
	partial_release_stream(ps)
	if st.opts.budget.memory > 0 {
		rebind_allocators(st.out, st.mv.ti, ps.out_alloc, st.caller_alloc)
	}
	at, keep := st.pieces.at, st.pieces.keep
	tape.destroy(&st.pieces)
	ps.finished = true
	ps.synced = false
	return {
		status   = .Complete,
		at       = at,
		keep     = keep,
		open     = nil,
		complete = ps.root_complete,
	}
}

@(private)
partial_rollback_stream :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, trunc_sink: bool) {
	h := &ps.refusing.loader
	if trunc_sink && st.sink != nil {
		if len(st.sink.entries) > ps.sink_from { resize(&st.sink.entries, ps.sink_from) }
		st.sink.truncated = ps.sink_saved_trunc
	}
	// Detach open `.Slice`/`.Dynamic` targets and sync open `.Fixed_List` lengths in reverse frame order before
	// `stream_cleanup` and `free_value` run so there is never a double-free, UAF, or leaked fixed-list element.
	if !ps.use_fallback && h.frames != nil {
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
	if ps.use_fallback || h.wrote_alloc {
		free_value(st.out, st.mv.ti, ps.out_alloc)
	} else {
		mem.zero(st.out, st.mv.ti.size)
	}
	tape.destroy(&st.pieces)
	ps.root_complete = {}
	ps.synced = false
	ps.failed = true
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

@(private)
fields_set_clear_bit :: #force_inline proc "contextless" (bits: ^[2]u64, wide: []u64, fi: int) {
	if fi < 0 { return }
	if fi < 128 {
		bits[fi / 64] &~= u64(1) << uint(fi % 64)
	} else if w := (fi - 128) / 64; w < len(wide) {
		wide[w] &~= u64(1) << uint((fi - 128) % 64)
	}
}

@(private)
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
		// Rebind `st.out` from the stream's memory budget to `st.caller_alloc` on pause so callers can safely free
		// `out` in either order (even freeing heap-allocated `out` before `partial_destroy(&st)`).
		if st.opts.budget.memory > 0 {
			rebind_allocators(st.out, st.mv.ti, ps.out_alloc, st.caller_alloc)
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
	} else if h.sp == 1 && !ps.root_closed && h.frames[1].kind == .Struct {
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
		ps.root_closed = true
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
		partial_rollback_fallback(st, ps, true)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = werr}
	}

	b_opts := walk_opts
	b_opts.dups = ps.policy
	b_opts.pieces = &st.pieces
	b_opts.scratch = ps.scr_alloc

	doc, berr := build_pieces(src, b_opts, ps.scr_alloc)
	if berr != nil {
		partial_rollback_fallback(st, ps, true)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = map_build_fault(berr, st.sink)}
	}
	defer tape.destroy(&doc)

	// Clear previous partial snapshot from `out` and reset sink slice before decoding the updated snapshot.
	free_value(st.out, st.mv.ti, st.caller_alloc)
	if st.sink != nil {
		if len(st.sink.entries) > ps.sink_from { resize(&st.sink.entries, ps.sink_from) }
		st.sink.truncated = ps.sink_saved_trunc
	}
	ps.root_complete = {}
	clear(&ps.complete_wide)

	if st.pieces.more && len(doc.nodes) == 0 {
		return {status = .Partial, at = st.pieces.at, keep = st.pieces.keep, open = st.pieces.open}
	}
	if len(doc.nodes) == 0 {
		partial_rollback_fallback(st, ps, true)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = Model_Error{kind = .Bad_Option, want = {text = "document"}}}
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
		partial_rollback_fallback(st, ps, false)
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = err}
	}

	ps.root_complete.bits = complete_tmp.bits
	if len(complete_tmp.wide) > 0 {
		if resize(&ps.complete_wide, len(complete_tmp.wide)) != nil {
			partial_rollback_fallback(st, ps, false)
			return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = runtime.Allocator_Error.Out_Of_Memory}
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
	ps.finished = true
	return {
		status   = .Complete,
		at       = at,
		keep     = keep,
		open     = nil,
		complete = ps.root_complete,
	}
}

@(private)
partial_rollback_fallback :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, trunc_sink: bool) {
	if trunc_sink && st.sink != nil {
		if len(st.sink.entries) > ps.sink_from { resize(&st.sink.entries, ps.sink_from) }
		st.sink.truncated = ps.sink_saved_trunc
	}
	free_value(st.out, st.mv.ti, st.caller_alloc)
	tape.destroy(&st.pieces)
	ps.root_complete = {}
	ps.failed = true
}
