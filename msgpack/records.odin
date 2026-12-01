package msgpack

import "base:intrinsics"
import "base:runtime"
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

@(private)
Path_Level :: struct {
	using level: build.Frame_Level,
	left:        u64,
	head, need:  u64,
}

// Opens a record stream over `src` framed as `.Concatenated`, `.Elements`, or `.Members`.
records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Msgpack, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	if spec > max(Spec) {
		panic("msgpack: spec out of range")
	}
	r.spec, r.steps = spec, tape.read_steps(opts)
	build.binary_records_init(&r.records, &r.frame, src, framing, &FORMATS[spec], opts, path, records_release)
	return
}

@(private)
records_release :: proc(r: ^tape.Records) {
	build.frame_free(&container_of(r, Records, "records").frame)
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Msgpack:
		return records_validate_as(r, out, .Msgpack, true, allocator) if lax else records_validate_as(r, out, .Msgpack, false, allocator)
	case .Compact:
		return records_validate_as(r, out, .Compact, true, allocator) if lax else records_validate_as(r, out, .Compact, false, allocator)
	}
	panic("msgpack: spec out of range")
}

@(require_results)
records_find :: proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Msgpack:
		return records_find_as(r, path, out, answers, .Msgpack, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Msgpack, false, read, allocator)
	case .Compact:
		return records_find_as(r, path, out, answers, .Compact, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Compact, false, read, allocator)
	}
	panic("msgpack: spec out of range")
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Msgpack:
		return records_scan_as(r, demand, out, docs, .Msgpack, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Msgpack, false, read, allocator)
	case .Compact:
		return records_scan_as(r, demand, out, docs, .Compact, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Compact, false, read, allocator)
	}
	panic("msgpack: spec out of range")
}

@(private)
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	n := 0
	if r.framing == .Concatenated && r.opts.runner != nil && r.opts.runner.threads > 0 && r.opts.pieces == nil && r.opts.budget.memory == 0 && r.max_bytes == 0 && r.quarantine == nil && !r.skip_bad && r.at != .Done && len(out) > 0 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM && tape.validate_dups(&FORMATS[S], r.opts) {
		done: bool
		if n, done = records_validate_parallel(r, out, S, LAX, caller); done {
			return n
		}
	}
	return n + records_validate_one(r, out[n:], S, LAX, caller)
}

@(private)
records_validate_one :: #force_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	when !LAX {
		if r.framing == .Concatenated && r.opts.pieces == nil && r.opts.budget.memory == 0 && r.max_bytes == 0 && r.quarantine == nil && !r.skip_bad {
			return records_validate_concat(r, out, S, caller)
		}
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate(r, out, &FORMATS[S], &RULES, caller, frame, walk_fn)
}

// Fast path for non-LAX `.Concatenated` validation without memory budget, `max_bytes`, quarantine, or `skip_bad`:
// keeps one `Walk` and inline `Level` stack alive across the entire sequence.
@(private = "file")
records_validate_concat :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, caller: runtime.Allocator) -> int {
	if !tape.validate_dups(&FORMATS[S], r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}
	if r.at == .Done || len(out) == 0 {
		return 0
	}
	stack: [WALK_LEVELS]Level = ---
	h: hook.No_Hooks
	regs: hook.Regs
	ctx := context
	w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
	limit := min(tape.read_depth(r.opts), MAX_LEVELS)
	base_depth := min(limit, WALK_LEVELS)
	walk_init(&w, r.src, &h, raw_data(stack[:]), limit, WALK_LEVELS, r.opts)
	w.allocator, w.ctx, w.depth = caller, &ctx, base_depth

	src_n := u64(len(r.src))
	for r.pos < src_n {
		w.tolerated, w.has_ext = false, false
		res := run(&w, r.pos, 0, 0, &regs, hook.no_hook)
		if intrinsics.expect(w.owned, false) {
			hook.levels_free(&w)
			w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
		}
		if intrinsics.expect(u8(res) != 0, false) {
			_, r.err, _ = hook.walk_error(res, &RULES)
			r.at = .Done
			return 0
		}
		r.pos = u64(res) >> 16
		r.index += 1
		r.at = .After
	}
	r.at = .Done
	return 0
}

@(private)
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	cap := min(len(out), len(answers))
	if can_parallel_concat(r, cap) && tape.path_dups(&FORMATS[S], r.opts) {
		if n, done := records_find_parallel(r, path, out, answers, cap, S, LAX, read, caller); done {
			return n
		}
	}
	return records_find_one(r, path, out, answers, S, LAX, read, caller)
}

@(private)
records_find_one :: #force_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	rewalk :: proc "contextless" (h: ^build.Finder, lo: u64) -> hook.Walk_Result {
		return finder_rewalk(h, lo, S, LAX)
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, build.finder_hook)
	}
	if r.framing == .Concatenated && r.opts.pieces == nil {
		stack: [WALK_LEVELS]Level = ---
		r.walk_stack = raw_data(stack[:])
		defer r.walk_stack = nil
		return build.records_find(r, path, out, answers, &FORMATS[S], &RULES, read, caller, respell, rewalk, frame, walk_fn)
	}
	return build.records_find(r, path, out, answers, &FORMATS[S], &RULES, read, caller, respell, rewalk, frame, walk_fn)
}

@(private)
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	cap := min(len(out), len(docs))
	if can_parallel_concat(r, cap) {
		if n, done := records_scan_parallel(r, demand, out, docs, cap, S, LAX, read, caller); done {
			return n
		}
	}
	return records_scan_one(r, demand, out, docs, S, LAX, read, caller)
}

@(private)
records_scan_one :: #force_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator, doc_alloc := runtime.Allocator{}, keep_block := false, lent_inout: ^[]tape.Node = nil) -> int {
	rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result {
		return walk_again((^Walk(S, build.Scanner, LAX, build.SCANNER_CAPS))(h.walk), h.b.doc.src, lo, regs, build.scanner_hook)
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, build.scanner_hook)
	}
	n: int
	if r.framing == .Concatenated && r.opts.pieces == nil {
		stack: [WALK_LEVELS]Level = ---
		r.walk_stack = raw_data(stack[:])
		defer r.walk_stack = nil
		n = build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, rewalk, node_bound, frame, walk_fn, doc_alloc, keep_block, lent_inout)
	} else {
		n = build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, rewalk, node_bound, frame, walk_fn, doc_alloc, keep_block, lent_inout)
	}
	for i in 0 ..< n {
		if out[i].err == nil && docs[i].format != nil {
			mark_dates(&docs[i])
		}
	}
	return n
}

@(private)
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
	return build.binary_record_frame(r, &FORMATS[S], allocator, get_rules, u8(Detail.No_Item), u8(Detail.Count_Too_Large), u8(Detail.Trailing), open, child, walk_fn)
}

@(private)
frame_open :: proc "contextless" (r: ^Records, lv: ^Path_Level, object: bool, depth: u64, $S: Spec) -> build.Frame_Step {
	n := u64(len(r.src))
	at := r.pos
	if at >= n || depth + 1 > tape.read_depth(r.opts) || r.steps <= 1 {
		return .Other
	}
	b := r.src[at]
	is_fix := (b >= 0x80 && b <= 0x8f) if object else (b >= 0x90 && b <= 0x9f)
	is_n := (b == 0xde || b == 0xdf) if object else (b == 0xdc || b == 0xdd)
	if !is_fix && !is_n {
		return .Other
	}
	arg, hl: u64
	if is_fix {
		arg, hl = u64(b & 0x0f), 1
	} else {
		wlen := arg_width(b)
		read: bool
		arg, read = read_arg(r.src, at, wlen)
		hl = u64(1 + wlen)
		if !read || (S == .Compact && !compact_container_ok(b, arg)) {
			return .Other
		}
	}
	pair := u64(object)
	if arg > (n - at - hl) >> pair {
		if !lv.passing || !build.binary_window_more(&r.records) {
			return .Other
		}
		lv.head, lv.need = at, max(u64) if arg > (max(u64) - at - hl) >> pair else at + hl + (arg << pair)
	}
	lv.left = arg
	r.steps -= 1
	r.pos = at + hl
	return .Done
}

@(private)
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

@(private, cold)
item_refused :: proc "contextless" (r: ^Records, res: hook.Walk_Result) -> build.Frame_Step {
	return build.binary_item_refused(&r.records, &r.frame, res, &RULES, u8(Detail.Count_Too_Large))
}

@(private)
frame_key :: proc(r: ^Records, $S: Spec) -> (u64, build.Frame_Step) {
	if r.steps == 0 {
		return 0, item_refused(r, hook.walk_result(r.pos, hook.WALK_STEPS))
	}
	h: build.Binary_Member_Key
	regs: hook.Regs
	levels: [2]Level
	w: Walk(S, build.Binary_Member_Key, false, hook.NO_HOOKS_CAPS)
	walk_init(&w, r.src, &h, raw_data(levels[:]), 2, 2, r.opts)
	w.depth = 2
	res := run(&w, r.pos, 1, FLAG_OBJECT | 2, &regs, build.binary_member_key_hook)
	if u8(res) != hook.WALK_STOPPED {
		return 0, item_refused(r, res if u8(res) != 0 else fault(u64(res) >> 16, .Truncated))
	}
	end := u64(res) >> 16
	r.key, r.took = h.key, w.tolerated
	return end, .Done
}

@(private)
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
	return build.binary_record_walk(r, lo, 0, h, regs, allocator, ctx, &RULES, u8(Detail.Count_Too_Large), walk_h, walk_none, take)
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
	if u8(res) == hook.WALK_STOPPED {
		none: hook.No_Hooks
		none_regs: hook.Regs
		wn: Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)
		walk_init(&wn, r.src, &none, r.walk_stack, limit, WALK_LEVELS, r.opts)
		wn.allocator, wn.ctx = allocator, ctx
		when LAX {
			wn.steps[0] = steps
		}
		wn.depth = min(wn.limit, WALK_LEVELS)
		end = run(&wn, lo, 0, 0, &none_regs, hook.no_hook)
		when LAX {
			end = hook.steps_result(end, wn.steps[0])
		}
		if intrinsics.expect(wn.owned, false) {
			hook.levels_free(&wn)
		}
		walked.tolerated ||= wn.tolerated
	}
	if u8(end) != 0 {
		_ = build.binary_item_refused(&r.records, &r.frame, end, &RULES, u8(Detail.Count_Too_Large))
		return
	}
	walked.hi, walked.ok = u64(end) >> 16, true
	r.pos, r.at = walked.hi, .After
	return
}
