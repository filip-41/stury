// Streaming entry (`check_stream`), duplicate-key repeat probe, factored replay, and result finalization.
package check

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(require_results)
check_stream :: proc(
	src: []u8,
	plan: ^Plan,
	format: ^tape.Format,
	opts: Options,
	walk_opts: tape.Options,
	sink: ^Sink,
	allocator: runtime.Allocator,
	$H: typeid,
	walk: proc "contextless" (src: []u8, opts: tape.Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	build_last: proc(src: []u8, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error) = nil,
) -> Result {
	if plan == nil || len(plan.records) == 0 {
		return {valid = false, err = {kind = .Bad_Option, keyword = "plan"}}
	}

	t_opts := walk_opts
	if opts.budget.depth > 0 { t_opts.budget.depth = opts.budget.depth }
	if opts.budget.nodes > 0 { t_opts.budget.nodes = opts.budget.nodes }
	if opts.budget.memory > 0 { t_opts.budget.memory = opts.budget.memory }
	if opts.budget.steps > 0 { t_opts.budget.steps = opts.budget.steps }
	if opts.budget.expansion > 0 { t_opts.budget.expansion = opts.budget.expansion }
	if opts.scratch.procedure != nil { t_opts.scratch = opts.scratch }
	if opts.seed != 0 && t_opts.seed == 0 { t_opts.seed = opts.seed }
	chk_opts := opts
	if chk_opts.seed == 0 { chk_opts.seed = t_opts.seed }

	rb: hook.Read_Budget = ---
	local_mb: hook.Memory_Budget = ---
	scratch, mem_b := init_check_scratch(&rb, &local_mb, t_opts, allocator)

	from := len(sink.entries) if sink != nil else 0
	h: H = ---
	memo: hook.Expected_Memo = ---
	ctx := context
	chk := checker_ptr(&h)
	when H == Refusing_Checker {
		open_buf: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
		h.open_keys = {}
		defer hook.open_keys_destroy(&h.open_keys)
	}
	defer checker_cleanup(chk)
	verdicts := Verdict_Memo{input = src}
	defer verdict_memo_end(&verdicts, scratch)

	Pass_Mode :: enum u8 { Factored, Runs, First_Dups }
	mode := Pass_Mode.Factored
	for {
		if mode != .Factored {
			sink_restore(sink, from)
			when H == Refusing_Checker {
				hook.open_keys_destroy(&h.open_keys)
			}
			checker_cleanup(chk)
		}
		regs := checker_start(chk, plan, src, format, chk_opts, sink, &memo, allocator, scratch, mem_b, &ctx)
		chk.hash_track = build_last != nil || chk.dups == .First
		start_regs := regs
		verdict_memo_start(chk, &verdicts, t_opts.budget)
		switch mode {
		case .Factored:   install_subwalk(chk, format, t_opts.pieces == nil, H, rawptr(walk))
		case .Runs:       chk.no_factor = true
		case .First_Dups: chk.no_factor, chk.judge_dups = true, true
		}
		load_xml_ext(chk, src, format, scratch)
		when H == Refusing_Checker {
			h.spent, h.held, h.nest, h.nest_open = false, {}, .None, 0
			hook.open_keys_init(&h.open_keys, open_buf[:], src, format, scratch, &ctx, t_opts.seed)
		}
		werr: tape.Error
		if chk.is_xml && (plan.has_xml_elem_ids || plan.has_xml_abstract) {
			chk.need_reread = true
		} else {
			_, werr, _ = walk(src, t_opts, &h, &regs, scratch, &ctx)
			when H == Refusing_Checker {
				settle_refusing_keys(&h, chk)
			}
			if werr == nil && chk.failed && chk.fatal == .None && !chk.need_reread && chk.dups == .Last && stops_under_last(chk) && chk.capture_depth == 0 && object_open(chk) {
				werr = probe_repeats(&h, src, t_opts, start_regs, scratch, &ctx, walk)
				if chk.need_reread && werr == nil && build_last == nil {
					mode = .Runs
					continue
				}
			}
		}
		if chk.xml_active && plan.has_xml_ids && werr == nil && chk.fatal == .None && !chk.need_reread && (sink != nil || !chk.failed) {
			xml_check_id_refs(chk)
		}
		if mode == .Factored && werr == nil && chk.fatal == .None && !chk.need_reread && !chk.dup_hit && !chk.failed && (sink == nil || len(sink.entries) == from) {
			return {valid = true, allocator = allocator}
		}
		if werr != nil {
			return finish_result(chk, hook.memory_budget_error(&rb.main, werr) if t_opts.budget.memory > 0 else werr, is_mem_refused(t_opts.budget.memory, &rb), allocator)
		}
		if chk.fatal != .None {
			return finish_result(chk, nil, is_mem_refused(t_opts.budget.memory, &rb), allocator)
		}
		if mode != .First_Dups && chk.dup_hit && chk.dups == .Refuse {
			return fail_refuse_dup(chk, plan, sink, from, is_mem_refused(t_opts.budget.memory, &rb), allocator)
		}
		if !chk.need_reread { break }
		if mode == .Factored && chk.reread_runs {
			mode = .Runs
			continue
		}
		if !chk.reread_runs {
			is_xml_reread := chk.is_xml && (plan.has_xml_elem_ids || plan.has_xml_abstract || (chk.xml_state != nil && chk.xml_state.saw_xsi))
			if chk.dups == .First && !is_xml_reread && mode != .First_Dups {
				mode = .First_Dups
				continue
			}
			if (chk.dups != .First || is_xml_reread) && build_last != nil {
				sink_restore(sink, from)
				b_opts := t_opts
				b_opts.dups = chk.dups
				rem_opts := chk_opts
				rem_opts.scratch = t_opts.scratch
				if t_opts.budget.steps > 0 {
					if chk.steps_used >= t_opts.budget.steps {
						chk.fatal = .Exceeded
						return finish_result(chk, nil, false, allocator)
					}
					rem := t_opts.budget.steps - chk.steps_used
					b_opts.budget.steps, rem_opts.budget.steps = rem, rem
				}
				if t_opts.budget.memory > 0 {
					rem_mem := hook.memory_budget_left(&rb.main)
					if rem_mem == 0 {
						chk.fatal = .Exceeded
						return finish_result(chk, nil, true, allocator)
					}
					b_opts.budget.memory, rem_opts.budget.memory = rem_mem, rem_mem
				}
				doc, berr := build_last(src, b_opts, scratch)
				if berr != nil {
					return finish_result(chk, hook.memory_budget_error(&rb.main, berr) if t_opts.budget.memory > 0 else berr, is_mem_refused(t_opts.budget.memory, &rb), allocator)
				}
				defer tape.destroy(&doc)
				if t_opts.budget.memory > 0 {
					rem_opts.budget.memory = hook.memory_budget_left(&rb.main)
					if rem_opts.budget.memory == 0 {
						chk.fatal = .Exceeded
						return finish_result(chk, nil, true, allocator)
					}
				}
				return check_document(&doc, plan, rem_opts, sink, allocator)
			}
			if chk.dups != .First || is_xml_reread {
				// Only a built document answers a later repeat of a key under `.Last`/`.Group` or XML abstract/`xsi:*`/element-ID rules.
				chk.fatal = .Unsupported
				return finish_result(chk, nil, false, allocator)
			}
		}
		break
	}
	if sink != nil { order_entries(sink, from) }
	return finish_result(chk, nil, is_mem_refused(t_opts.budget.memory, &rb), allocator)
}

// Walks `src` again for a repeated key in the containers a stopped check left open, setting `need_reread` when one
// repeats or when the walk did not meet them all.
@(private = "file", cold, optimization_mode = "favor_size")
probe_repeats :: #force_no_inline proc(
	hh: ^$H,
	src: []u8,
	t_opts: tape.Options,
	start: hook.Regs,
	scratch: runtime.Allocator,
	ctx: ^runtime.Context,
	walk: proc "contextless" (src: []u8, opts: tape.Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
) -> tape.Error {
	h := checker_ptr(hh)
	saved_nodes, saved_budget := h.nodes_seen, h.budget.nodes
	h.budget.nodes = 0
	keys_room: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
	probe: Repeat_Probe
	hook.open_keys_init(&probe.keys, keys_room[:], src, h.format, scratch, ctx, t_opts.seed)
	h.repeat_probe, h.capture_depth, h.direct = &probe, 1, false
	regs := hook.Regs{start.a, u64(uintptr(&DEAD_RECORD)), start.c}
	_, err, _ := walk(src, t_opts, hh, &regs, scratch, ctx)
	hook.open_keys_finish(&probe.keys)
	h.need_reread = probe.keys.repeat != hook.NO_REPEAT || probe.keys.refused != nil || probe.reached < h.sp
	hook.open_keys_destroy(&probe.keys)
	h.nodes_seen, h.budget.nodes = saved_nodes, saved_budget
	h.repeat_probe, h.capture_depth = nil, 0
	h.direct = can_direct(h)
	return err
}

@(private = "file", optimization_mode = "favor_size")
checker_subwalk_trampoline :: proc(sub_src: []u8, w_opts: tape.Options, sub: ^Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, target: rawptr) -> (u64, tape.Error, bool) {
	fn := (proc "contextless" (src: []u8, opts: tape.Options, h: ^Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool))(target)
	return fn(sub_src, w_opts, sub, regs, a, ctx)
}

@(private = "file", optimization_mode = "favor_size")
refusing_subwalk_trampoline :: proc(sub_src: []u8, w_opts: tape.Options, sub: ^Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, target: rawptr) -> (u64, tape.Error, bool) {
	fn := (proc "contextless" (src: []u8, opts: tape.Options, h: ^Refusing_Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool))(target)
	rc: Refusing_Checker = ---
	rc.checker = sub^
	if !sub.frames_heap { rc.checker.frames = rc.checker.frames_buf[:] }
	rc.checker.trackers.allocator, rc.checker.ctx = sub.scratch, ctx
	open_buf: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
	rc.open_keys = {}
	rc.spent, rc.held, rc.nest, rc.nest_open = false, {}, .None, 0
	hook.open_keys_init(&rc.open_keys, open_buf[:], sub_src, rc.checker.format, sub.scratch, ctx, w_opts.seed)
	defer hook.open_keys_destroy(&rc.open_keys)
	n, werr, tol := fn(sub_src, w_opts, &rc, regs, a, ctx)
	settle_refusing_keys(&rc, &rc.checker)
	sub^ = rc.checker
	sub.ctx = ctx
	if !rc.checker.frames_heap { sub.frames = sub.frames_buf[:] }
	return n, werr, tol
}

@(private = "file")
install_subwalk :: #force_inline proc(
	chk: ^Checker,
	format: ^tape.Format,
	allow_rewalk: bool,
	$H: typeid,
	walk: rawptr,
) {
	if format == nil || !allow_rewalk || .Walks_Alone not_in format.caps {
		return
	}
	chk.subwalk_target = walk
	when H == Checker {
		chk.subwalk_fn = checker_subwalk_trampoline
	} else {
		chk.subwalk_fn = refusing_subwalk_trampoline
	}
}

// Unified local replay of a failed factored container from either an in-memory `doc` (`doc != nil`) or a JSON stream slice.
@(private, cold, optimization_mode = "favor_size")
replay_factored :: #force_no_inline proc(h: ^Checker, owner, inst_owner, orig_owner: ^Record, doc: ^tape.Document, node: tape.Node_Index, open_at, close_end: u64) -> bool {
	is_doc := doc != nil
	if h.sub_level >= MAX_SUB_LEVEL {
		h.fatal = .Exceeded
		return false
	}
	if is_doc {
		if depth_exceeded(h) { return false }
	} else if close_end > u64(len(h.src)) || close_end <= open_at || h.subwalk_fn == nil {
		return false
	}
	mark := len(h.sink.entries) if h.sink != nil else 0
	sub_src := doc.src if is_doc else h.src[open_at:close_end]
	sub_fmt := doc.format if is_doc else h.format
	sub_ext := (doc.ext if doc.ext != nil else h.xml_ext) if is_doc else h.xml_ext

	sub: Checker = ---
	memo: hook.Expected_Memo = ---
	ctx := h.ctx^
	sub_checker_begin(h, &sub, sub_src, sub_fmt, sub_ext, h.sink, &memo, &ctx, false, true, orig_owner, inst_owner, nil, h.sp + h.nest_depth, h.at_bias + (0 if is_doc else open_at))
	defer sub_checker_end(h, &sub, false, false)

	if is_doc {
		_ = walk_document_node(&sub, doc, node, owner)
	} else {
		t_opts := tape.Options{dups = h.dups, scratch = h.scratch}
		if h.budget.depth > 0 {
			if used := h.sp + h.nest_depth; used >= int(h.budget.depth) {
				h.fatal = .Exceeded
				sink_restore(h.sink, mark)
				return false
			} else {
				t_opts.budget.depth = u32(int(h.budget.depth) - used)
			}
		}
		if h.budget.steps > 0 {
			if h.steps_used >= h.budget.steps {
				h.fatal = .Exceeded
				sink_restore(h.sink, mark)
				return false
			}
			t_opts.budget.steps = h.budget.steps - h.steps_used
		}
		sub_regs := hook.Regs{b = u64(uintptr(&h.plan.solo[2 * int(owner.meta) + 1]))}
		_, werr, _ := h.subwalk_fn(sub_src, t_opts, &sub, &sub_regs, h.scratch, &ctx, h.subwalk_target)
		if werr != nil {
			if h.fatal == .None {
				_, is_ex := werr.(tape.Exceeded)
				h.fatal = .Exceeded if is_ex else .Walk
			}
			sink_restore(h.sink, mark)
			return false
		}
	}
	if sub.fatal != .None {
		h.fatal = sub.fatal
		sink_restore(h.sink, mark)
		return false
	}
	if sub.need_reread {
		sink_restore(h.sink, mark)
		h.need_reread, h.reread_runs = true, false
		return false
	}
	if sub.first_recorded && !h.first_recorded && !h.quiet { copy_first_error(h, &sub) }
	return h.sink != nil || h.first_recorded
}

@(private = "file")
load_xml_ext :: proc(chk: ^Checker, src: []u8, format: ^tape.Format, scratch: runtime.Allocator) {
	if format != nil && format.text_ext != nil {
		if ext, ok := format.text_ext(src, scratch); ok && ext != nil {
			chk.xml_ext, chk.xml_ext_owned = ext, true
		}
	}
}

@(private = "file")
settle_refusing_keys :: proc(h: ^Refusing_Checker, chk: ^Checker) {
	hook.open_keys_finish(&h.open_keys)
	if h.open_keys.refused != nil {
		if chk.fatal == .None { chk.fatal = .No_Memory }
	} else if h.open_keys.repeat != hook.NO_REPEAT {
		chk.dup_hit, chk.dup_at = true, h.open_keys.repeat
	}
}

@(private)
is_mem_refused :: proc "contextless" (limit: u64, rb: ^hook.Read_Budget) -> bool {
	return limit > 0 && (rb.main.refused || (rb.main.peer != nil && rb.main.peer.refused))
}

@(private = "file", cold, optimization_mode = "favor_size")
fail_refuse_dup :: proc(chk: ^Checker, plan: ^Plan, sink: ^Sink, from: int, mem_refused: bool, allocator: runtime.Allocator) -> Result {
	// The walk may have ended inside a value or a choice, and the repeat is named at the root.
	saved_sp, saved_sink, saved_buffering := chk.sp, chk.sink, chk.buffering_choice
	chk.quiet, chk.sp, chk.sink, chk.buffering_choice = false, 0, sink, false
	emit_or_first(chk, .Duplicate_Key, chk.dup_at, "duplicateKey", "", &plan.records[0])
	chk.sp, chk.sink, chk.buffering_choice = saved_sp, saved_sink, saved_buffering
	if sink != nil { order_entries(sink, from) }
	chk.failed = true
	return finish_result(chk, nil, mem_refused, allocator)
}

@(private)
untracked_ptr :: #force_inline proc "contextless" (p: ^$T) -> ^T {
	return (^T)(uintptr(p))
}

@(private = "file")
checker_ptr :: #force_inline proc "contextless" (h: ^$H) -> ^Checker {
	when H == Checker {
		return h
	} else {
		return &h.checker
	}
}


@(private)
finish_result :: proc(h: ^Checker, err: tape.Error, mem_refused: bool, allocator: runtime.Allocator) -> Result {
	if err != nil {
		destroy_first_arena(h)
		_, is_ex := err.(tape.Exceeded)
		_, is_oom := err.(runtime.Allocator_Error)
		k := Error_Kind.Exceeded if is_ex else Error_Kind.No_Memory if is_oom else Error_Kind.Walk
		return {valid = false, err = {kind = k, walk_err = err}, allocator = allocator}
	}
	if h.fatal != .None {
		destroy_first_arena(h)
		k := Error_Kind.Exceeded if (h.fatal == .No_Memory && mem_refused) else h.fatal
		return {valid = false, err = {kind = k}, allocator = allocator}
	}
	if !h.failed && !h.need_reread && (h.sink == nil || len(h.sink.entries) == h.sink_from) {
		destroy_first_arena(h)
		return {valid = true, allocator = allocator}
	}
	if h.sink != nil {
		destroy_first_arena(h)
		first := h.sink.entries[h.sink_from] if len(h.sink.entries) > h.sink_from else Check_Error{kind = .Unsupported if h.need_reread else .Not_Allowed}
		return {valid = false, err = first, allocator = allocator}
	}
	res := Result{
		valid = false,
		err = h.first_err if h.first_recorded else Check_Error{kind = .Unsupported if h.need_reread else .Not_Allowed},
		allocator = allocator,
		arena = h.first_arena,
	}
	h.first_arena = nil
	return res
}

