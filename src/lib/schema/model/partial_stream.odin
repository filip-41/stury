// Resumable incremental `Partial_Stream` lifecycle, state initialization, and streaming feed driver.
package model

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/regex"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(private)
Partial_Flag :: enum u8 {
	Started,
	Finished,
	Failed,
	Use_Fallback,
	Synced,
	Root_Closed,
	Open_Keys_Ready,
	Sink_Saved_Trunc,
}

@(private)
Partial_Flags :: bit_set[Partial_Flag; u8]

@(private)
Partial_State :: struct {
	rb:            hook.Read_Budget,
	mb:            hook.Memory_Budget,
	out_alloc:     runtime.Allocator,
	scr_alloc:     runtime.Allocator,
	frames:        [STREAM_INLINE_FRAMES]Stream_Frame,
	spill_buf:     [256]u8,
	re_spill:      regex.Spill_Arena,
	memo:          hook.Expected_Memo,
	ok_room:       [hook.OPEN_KEYS_INLINE]hook.Open_Key,
	refusing:      Refusing_Loader,
	regs:          hook.Regs,
	root_complete: Fields_Set,
	complete_wide: [dynamic]u64,
	sink_from:     int,
	format:        ^tape.Format,
	policy:        tape.Duplicates,
	flags:         Partial_Flags,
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
	out^ = {}

	state_alloc := opts.scratch if opts.scratch.procedure != nil else allocator
	ps, aerr := new(Partial_State, state_alloc)
	if aerr != nil || ps == nil {
		return runtime.Allocator_Error.Out_Of_Memory
	}
	ps.sink_from = len(sink.entries) if sink != nil else 0
	if sink != nil && sink.truncated { ps.flags += {.Sink_Saved_Trunc} }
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

@(private = "file")
partial_destroy_core :: proc(st: ^Partial_Stream_Core) {
	ps := st.state
	if ps == nil {
		tape.destroy(&st.pieces)
		return
	}
	state_alloc := st.opts.scratch if st.opts.scratch.procedure != nil else st.caller_alloc

	if .Started in ps.flags && .Use_Fallback not_in ps.flags && ps.flags & {.Finished, .Failed} == {} {
		h := &ps.refusing.loader
		if .Synced in ps.flags {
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
	} else if .Started in ps.flags && .Use_Fallback not_in ps.flags && .Open_Keys_Ready in ps.flags {
		hook.open_keys_destroy(&ps.refusing.open_keys)
		ps.flags -= {.Open_Keys_Ready}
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
	if .Open_Keys_Ready in ps.flags {
		hook.open_keys_destroy(&ps.refusing.open_keys)
		ps.flags -= {.Open_Keys_Ready}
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
	if ps.flags & {.Finished, .Failed} != {} {
		return {status = .Error, at = st.pieces.at, keep = st.pieces.keep, err = Model_Error{kind = .Bad_Option, want = {text = "stream"}}}
	}

	if .Started not_in ps.flags {
		policy, ok := resolve_dups(st.opts.dups, format)
		if !ok {
			ps.flags += {.Failed}
			return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "dups"}}}
		}
		ps.format = format
		ps.policy = policy
		if !st.mv.plan.can_stream || policy == .Group || policy == .Last || (policy == .First && plan_needs_fallback_non_refuse(st.mv.plan)) {
			ps.flags += {.Use_Fallback}
		}
		partial_start_state(st, ps, format, policy, walk_opts, H)
		ps.flags += {.Started}
	} else if ps.format != format {
		return partial_fail_stream(st, ps, true, Model_Error{kind = .Bad_Option, want = {text = "format"}})
	}

	st.pieces.from = from
	st.pieces.last = last

	if .Use_Fallback in ps.flags {
		return partial_feed_fallback(st, ps, src, from, last, walk_opts, build_pieces)
	}
	return partial_feed_stream(st, ps, src, from, last, walk_opts, H, piece_walk, build_pieces)
}

@(private = "file")
plan_needs_fallback_non_refuse :: proc(plan: ^Type_Plan) -> bool {
	for &tn in plan.nodes {
		if tn.kind == .Map { return true }
	}
	for &si in plan.structs {
		if si.forbid_extra { return true }
	}
	return false
}

@(private = "file")
partial_start_state :: proc(st: ^Partial_Stream_Core, ps: ^Partial_State, format: ^tape.Format, policy: tape.Duplicates, walk_opts: $WOpts, $H: typeid) {
	if .Use_Fallback in ps.flags {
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
		open_seed: u64
		when intrinsics.type_has_field(WOpts, "seed") {
			open_seed = walk_opts.seed
		}
		hook.open_keys_init(&ps.refusing.open_keys, ps.ok_room[:], nil, format, scr_alloc, &h.ctx, open_seed)
		ps.refusing.saved_b, ps.refusing.done_saved_b, ps.refusing.passing, ps.refusing.done_sp, ps.refusing.mode = 0, 0, 0, 0, .Active
		ps.flags += {.Open_Keys_Ready}
	}

	ps.regs = {STREAM_NO_LIMIT, u64(uintptr(&st.mv.plan.root_field) + size_of(Stream_Field)), u64(uintptr(st.out))}
}

@(private = "file")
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
		return partial_fail_stream(st, ps, true, werr)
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

	if .Synced in ps.flags {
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
		ps.flags -= {.Synced}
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
		if from == 0 {
			partial_rollback_stream(st, ps, true)
			ps.flags -= {.Failed}
			ps.flags += {.Use_Fallback}
			partial_start_state(st, ps, ps.format, ps.policy, walk_opts, H)
			st.pieces.from = from
			st.pieces.last = last
			return partial_feed_fallback(st, ps, src, from, last, walk_opts, build_pieces)
		}
		return partial_fail_stream(st, ps, true, Model_Error{kind = .Unsupported, want = {text = "fallback"}})
	}

	when H == Partial_Refusing_Hook {
		if walk_err != nil || !st.pieces.more {
			hook.open_keys_finish(&ps.refusing.open_keys)
		} else {
			hook.open_keys_check_open(&ps.refusing.open_keys)
		}
		dup_at, dup_err := ps.refusing.open_keys.repeat, ps.refusing.open_keys.refused
		if dup_err != nil {
			return partial_fail_stream(st, ps, true, stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory))
		}
		if dup_at != hook.NO_REPEAT {
			if f, is_f := walk_err.(tape.Fault); walk_err == nil || (is_f && f.at > dup_at) {
				at, keep := st.pieces.at, st.pieces.keep
				partial_rollback_stream(st, ps, true)
				if st.sink != nil { _ = sink_push(st.sink, .Duplicate_Key, dup_at, nil) }
				return {status = .Error, at = at, keep = keep, err = Model_Error{kind = .Duplicate_Key, at = dup_at}}
			}
		}
	}

	if walk_err != nil {
		if _, is_oom := walk_err.(runtime.Allocator_Error); is_oom && st.opts.budget.memory > 0 {
			return partial_fail_stream(st, ps, true, stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory))
		}
		return partial_fail_stream(st, ps, true, walk_err)
	}

	if st.pieces.more && h.first.kind == .None && !h.oom && h.budget.exceeded.kind == .None {
		partial_check_open_bounds(h)
	}

	if st.sink != nil && len(st.sink.entries) - ps.sink_from > 1 {
		order_sink(st.sink, ps.sink_from)
	}
	if h.budget.exceeded.kind != .None {
		return partial_fail_stream(st, ps, false, tape.Error(h.budget.exceeded))
	}
	if h.oom {
		return partial_fail_stream(st, ps, false, stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory))
	}
	if h.first.kind != .None {
		first_err := h.first
		h.first = {}
		return partial_fail_stream(st, ps, false, first_err)
	}

	// Capture completed fields and sync open containers into `out`.
	if !partial_sync_stream_state(st, ps, h, st.pieces.more) {
		return partial_fail_stream(st, ps, false, stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory))
	}

	if st.pieces.more {
		// Clone any unowned open `Map.cur_key` into `h.scratch` before the caller's window advances.
		if !partial_clone_map_keys(h) {
			return partial_fail_stream(st, ps, false, stream_oom_error(&ps.rb, &ps.mb, st.opts.budget.memory))
		}
		// Rebind `st.out` from the stream's memory budget to `st.caller_alloc` on pause only after all fallible
		// pause steps succeed, so callers can safely free `out` in either order while rollback still sees `ps.out_alloc`.
		if st.opts.budget.memory > 0 {
			rebind_allocators(st.out, st.mv.ti, ps.out_alloc, st.caller_alloc)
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
		ps.flags += {.Synced}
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
