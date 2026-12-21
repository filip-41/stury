package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Record-stream reads over MessagePack sequences (`.Concatenated`), array elements (`.Elements`),
// and map members (`.Members`).

Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	steps:         u64,
	took:          bool,
	walk_stack:    [^]Level,
	frame:         build.Frame(Path_Level),
	next:          Path_Level,
}

@(private = "file")
Path_Level :: struct {
	using level: build.Frame_Level,
	left:        u64,
	head, need:  u64,
}

// Opens a record stream over `src` framed as `.Concatenated`, `.Elements`, or `.Members`.
records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Msgpack, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec, r.steps = spec, tape.read_steps(opts)
	binary.records_init(&r.records, &r.frame, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, records_release)
	return
}

@(private = "file")
records_release :: proc(r: ^tape.Records) {
	build.frame_free(&container_of(r, Records, "records").frame)
}

// Validates all records remaining in `r`. Requires `hook.READ_STACK`; parallel `.Concatenated` requires `budget.steps == 0`.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(hook.READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Msgpack:
		return records_validate_as(r, out, .Msgpack, true, allocator) if lax else records_validate_as(r, out, .Msgpack, false, allocator)
	case .Compact:
		return records_validate_as(r, out, .Compact, true, allocator) if lax else records_validate_as(r, out, .Compact, false, allocator)
	}
	return 0
}

// Reads up to `len(out)` record spans from `r`. Requires `hook.READ_STACK`; parallel `.Concatenated` requires `budget.steps == 0`.
@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(hook.READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Msgpack:
		return records_next_as(r, out, .Msgpack, true, allocator) if lax else records_next_as(r, out, .Msgpack, false, allocator)
	case .Compact:
		return records_next_as(r, out, .Compact, true, allocator) if lax else records_next_as(r, out, .Compact, false, allocator)
	}
	return 0
}

// Scans up to `min(len(out), len(docs))` records from `r`. Requires `hook.READ_STACK`; parallel `.Concatenated` requires `budget.steps == 0`.
@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(hook.READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Msgpack:
		return records_scan_as(r, demand, out, docs, .Msgpack, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Msgpack, false, read, allocator)
	case .Compact:
		return records_scan_as(r, demand, out, docs, .Compact, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Compact, false, read, allocator)
	}
	return 0
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	when !LAX {
		if r.framing == .Concatenated && !r.skip_bad && r.opts.budget.memory == 0 {
			if !tape.validate_dups(&FORMATS[S], r.opts) {
				r.err, r.at = tape.Bad_Option{"dups"}, .Done
				return 0
			}
			if r.at == .Done || len(out) == 0 {
				return 0
			}
			n := 0
			if can_parallel_concat(r, len(out), 1) {
				done: bool
				if n, done = records_validate_parallel(r, out, S, caller); done {
					return n
				}
			}
			if r.opts.pieces == nil && r.max_bytes == 0 && r.quarantine == nil {
				return n + records_validate_concat(r, out, S, caller)
			}
			return n + records_validate_one(r, out[n:], S, LAX, caller)
		}
	}
	return records_validate_one(r, out, S, LAX, caller)
}

@(private = "file")
records_validate_one :: #force_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate(r, out, &FORMATS[S], &RULES, caller, frame, walk_fn)
}

@(private)
validate_concat_walk_init :: #force_inline proc "contextless" (w: ^Walk($S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS), src: []u8, h: ^hook.No_Hooks, stack: [^]Level, opts: Options, alloc: runtime.Allocator, ctx: ^runtime.Context) -> (base_depth: u64) {
	limit := min(tape.read_depth(opts), MAX_LEVELS)
	base_depth = min(limit, WALK_LEVELS)
	walk_init(w, src, h, stack, limit, WALK_LEVELS, opts)
	w.allocator, w.ctx, w.depth = alloc, ctx, base_depth
	return
}

@(private)
validate_concat_span :: #force_inline proc "contextless" (w: ^Walk($S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS), stack: [^]Level, base_depth: u64, regs: ^hook.Regs, cur: ^u64, stop, max_bytes: u64, count: ^u64, $CHECK_ASTRAY: bool) -> (fatal: tape.Error, astray: bool) {
	pos := cur^
	n := u64(0)
	for pos < stop {
		w.tolerated = false
		res := run(w, pos, 0, 0, regs, hook.no_hook)
		hook.levels_reset(w, stack, WALK_LEVELS, base_depth)
		if intrinsics.expect(u8(res) != 0, false) {
			_, fatal, _ = hook.walk_error(res, &RULES)
			break
		}
		end := u64(res) >> 16
		when CHECK_ASTRAY {
			if intrinsics.expect(end > stop, false) {
				astray = true
				break
			}
		}
		if intrinsics.expect(max_bytes != 0 && end - pos > max_bytes, false) {
			fatal = tape.Fault{at = pos, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
			break
		}
		pos = end
		n += 1
	}
	cur^, count^ = pos, n
	return
}

// Fast path for non-LAX `.Concatenated` validation without memory budget, `max_bytes`, quarantine, or `skip_bad`:
// keeps one `Walk` and inline `Level` stack alive across the entire sequence.
@(private = "file")
records_validate_concat :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, caller: runtime.Allocator) -> int {
	_ = out
	stack: [WALK_LEVELS]Level = ---
	h: hook.No_Hooks
	regs: hook.Regs
	ctx := context
	w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
	base_depth := validate_concat_walk_init(&w, r.src, &h, raw_data(stack[:]), r.opts, caller, &ctx)
	count: u64
	fatal, _ := validate_concat_span(&w, raw_data(stack[:]), base_depth, &regs, &r.pos, u64(len(r.src)), 0, &count, false)
	r.index += count
	r.err = fatal
	r.at = .Done
	return 0
}

@(private = "file")
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	when !LAX {
		if can_parallel_concat(r, len(out)) && tape.validate_dups(&FORMATS[S], r.opts) {
			if n, done := records_next_parallel(r, out, len(out), S, caller); done {
				return n
			}
		}
	}
	return records_next_one(r, out, S, LAX, caller)
}

@(private = "file")
records_next_concat_stack :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	stack: [WALK_LEVELS]Level = ---
	r.walk_stack = raw_data(stack[:])
	defer r.walk_stack = nil
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_next(r, out, &FORMATS[S], &RULES, caller, frame, walk_fn)
}

@(private)
records_next_one :: #force_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	if r.framing == .Concatenated && r.opts.pieces == nil {
		return records_next_concat_stack(r, out, S, LAX, caller)
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_next(r, out, &FORMATS[S], &RULES, caller, frame, walk_fn)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	when !LAX {
		cap := min(len(out), len(docs))
		if can_parallel_concat(r, cap) {
			if n, done := records_scan_parallel(r, demand, out, docs, cap, S, read, caller); done {
				return n
			}
		}
	}
	return records_scan_one(r, demand, out, docs, S, LAX, read, caller)
}

@(private = "file")
records_scan_concat_stack :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator, doc_alloc: runtime.Allocator, keep_block: bool, lent_inout: ^[]tape.Node) -> int {
	stack: [WALK_LEVELS]Level = ---
	r.walk_stack = raw_data(stack[:])
	defer r.walk_stack = nil
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, build.scanner_hook)
	}
	return build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, scanner_rewalk(S, LAX), build.default_node_bound, frame, walk_fn, doc_alloc, keep_block, lent_inout)
}

@(private)
records_scan_one :: #force_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator, doc_alloc := runtime.Allocator{}, keep_block := false, lent_inout: ^[]tape.Node = nil) -> int {
	n: int
	if r.framing == .Concatenated && r.opts.pieces == nil {
		n = records_scan_concat_stack(r, demand, out, docs, S, LAX, read, caller, doc_alloc, keep_block, lent_inout)
	} else {
		frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
			return record_frame(container_of(r, Records, "records"), S, a)
		}
		walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
			return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, build.scanner_hook)
		}
		n = build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, scanner_rewalk(S, LAX), build.default_node_bound, frame, walk_fn, doc_alloc, keep_block, lent_inout)
	}
	for i in 0 ..< n {
		if out[i].err == nil {
			finish_dates(&docs[i], nil)
		}
	}
	return n
}

@(private = "file")
record_frame :: #force_inline proc(r: ^Records, $S: Spec, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	get_rules :: #force_inline proc "contextless" () -> ^tape.Rules { return &RULES }
	open :: proc(r: ^Records, outer, lv: ^Path_Level, object: bool, depth: u64) -> build.Frame_Step {
		_ = outer
		return frame_open(r, lv, object, depth, S)
	}
	child :: #force_inline proc(r: ^Records, lv: ^Path_Level, object: bool) -> (u64, build.Frame_Step) {
		return frame_child(r, lv, object, S)
	}
	walk_fn :: proc(src: []u8, lo: u64, lax: bool, opts: Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64) {
		if lax { return walk_item(src, lo, S, true, opts, limit, steps, h, regs, a, ctx, hook.no_hook) }
		return walk_item(src, lo, S, false, opts, limit, steps, h, regs, a, ctx, hook.no_hook)
	}
	get_codes :: proc "contextless" () -> binary.Detail_Codes { return DETAILS }
	return binary.record_frame(r, &FORMATS[S], allocator, get_rules, get_codes, open, child, walk_fn)
}

@(private = "file")
frame_open :: proc "contextless" (r: ^Records, lv: ^Path_Level, object: bool, depth: u64, $S: Spec) -> build.Frame_Step {
	n := u64(len(r.src))
	at := r.pos
	if at >= n || depth + 1 > tape.read_depth(r.opts) || r.steps <= 1 {
		return .Other
	}
	arg, hl, ok := read_container_head(r.src, at, object, S)
	if !ok {
		return .Other
	}
	pair := u64(object)
	if arg > (n - at - hl) >> pair {
		if !lv.passing || !tape.window_more(&r.records) {
			return .Other
		}
		lv.head, lv.need = at, max(u64) if arg > (max(u64) - at - hl) >> pair else at + hl + (arg << pair)
	}
	lv.left = arg
	r.steps -= 1
	r.pos = at + hl
	return .Done
}

@(private = "file")
frame_child :: #force_inline proc(r: ^Records, lv: ^Path_Level, object: bool, $S: Spec) -> (u64, build.Frame_Step) {
	if lv.left == 0 {
		return r.pos, .End
	}
	next := Path_Level{left = lv.left}
	at := r.pos
	if object {
		s: build.Frame_Step
		if at, s = frame_key(r, S); s != .Done {
			return 0, s
		}
	}
	next.left -= 1
	if !lv.passing && lv == build.frame_level(&r.frame, len(r.path)) {
		r.next = next
	} else {
		lv.left = next.left
	}
	return at, .Done
}

@(private = "file")
frame_key :: proc(r: ^Records, $S: Spec) -> (u64, build.Frame_Step) {
	if r.steps == 0 {
		return 0, binary.item_refused(&r.records, &r.frame, hook.walk_result(r.pos, hook.WALK_STEPS), &RULES, DETAILS)
	}
	h: hook.Member_Key
	regs: hook.Regs
	levels: [2]Level
	w: Walk(S, hook.Member_Key, false, hook.NO_HOOKS_CAPS)
	walk_init(&w, r.src, &h, raw_data(levels[:]), 2, 2, r.opts)
	w.depth = 2
	res := run(&w, r.pos, 1, FLAG_OBJECT | 2, &regs, hook.member_key_hook)
	if u8(res) != hook.WALK_STOPPED {
		return 0, binary.item_refused(&r.records, &r.frame, res if u8(res) != 0 else fault(u64(res) >> 16, .Truncated), &RULES, DETAILS)
	}
	end := u64(res) >> 16
	r.key, r.took = h.key, w.tolerated
	return end, .Done
}

@(private = "file")
record_walk :: proc(r: ^Records, $S: Spec, $LAX: bool, lo: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> build.Record_Walk {
	if r.walk_stack != nil {
		return record_walk_concat(r, S, LAX, lo, h, regs, allocator, ctx, on)
	}
	walk_h :: proc "contextless" (src: []u8, lo: u64, opts: Options, limit, steps: u64, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64) {
		return walk_item(src, lo, S, LAX, opts, limit, steps, h, regs, a, ctx, on)
	}
	walk_none :: proc "contextless" (src: []u8, lo: u64, opts: Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64) {
		return walk_item(src, lo, S, LAX, opts, limit, steps, h, regs, a, ctx, hook.no_hook)
	}
	take :: proc(r: ^Records) {
		build.frame_level(&r.frame, len(r.path)).left = r.next.left
	}
	return binary.record_walk(r, lo, 0, h, regs, allocator, ctx, &RULES, DETAILS, walk_h, walk_none, take)
}

// Reuses the batch-owned `r.walk_stack` across `.Concatenated` records without setting up a fresh 8 KiB stack per record.
@(private = "file")
record_walk_concat :: #force_inline proc(r: ^Records, $S: Spec, $LAX: bool, lo: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (walked: build.Record_Walk) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	limit := min(tape.read_depth(r.opts), MAX_LEVELS)
	when LAX {
		steps := tape.read_steps(r.opts)
	}
	w: Walk(S, H, LAX, C)
	walk_init(&w, r.src, h, r.walk_stack, limit, WALK_LEVELS, r.opts)
	w.allocator, w.ctx = allocator, ctx
	when LAX {
		w.steps[0] = steps
	}
	w.depth = hook.held_depth(h, regs, min(w.limit, WALK_LEVELS))
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	when .Walk in C {
		h.walk = &w
	}
	res := run(&w, lo, 0, 0, regs, on)
	when .Walk in C {
		h.walk = nil
	}
	when LAX {
		res = hook.steps_result(res, w.steps[0])
	}
	if intrinsics.expect(w.owned, false) {
		hook.levels_free(&w)
	}
	walked.res, walked.tolerated = res, w.tolerated
	end := res
	if intrinsics.expect(u8(res) == hook.WALK_STOPPED, false) {
		var_tol: bool
		end, var_tol = rewalk_concat_end(r, lo, S, LAX, limit, allocator, ctx)
		walked.tolerated ||= var_tol
	}
	if u8(end) != 0 {
		_ = binary.item_refused(&r.records, &r.frame, end, &RULES, DETAILS)
		return
	}
	walked.hi, walked.ok = u64(end) >> 16, true
	r.pos, r.at = walked.hi, .After
	return
}

@(private = "file", cold)
rewalk_concat_end :: #force_no_inline proc(r: ^Records, lo: u64, $S: Spec, $LAX: bool, limit: u64, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool) {
	none: hook.No_Hooks
	none_regs: hook.Regs
	wn: Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)
	walk_init(&wn, r.src, &none, r.walk_stack, limit, WALK_LEVELS, r.opts)
	wn.allocator, wn.ctx = allocator, ctx
	when LAX {
		wn.steps[0] = tape.read_steps(r.opts)
	}
	wn.depth = min(wn.limit, WALK_LEVELS)
	end := run(&wn, lo, 0, 0, &none_regs, hook.no_hook)
	when LAX {
		end = hook.steps_result(end, wn.steps[0])
	}
	if intrinsics.expect(wn.owned, false) {
		hook.levels_free(&wn)
	}
	return end, wn.tolerated
}
