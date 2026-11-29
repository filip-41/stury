package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Shared hook-protocol wrappers, count-short deferral, and record framing/walking helpers for binary formats (CBOR and MessagePack).

// Hook used by binary record framing to capture a single map member key token and stop immediately.
Binary_Member_Key :: struct {
	protocol: hook.Protocol(hook.NO_HOOKS_CAPS, hook.Unused, hook.Unused, hook.Unused),
	key:      tape.Token,
}

binary_member_key_hook :: #force_inline proc "contextless" (h: ^Binary_Member_Key, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.key = t
	return s, .Stop
}

// Handles an oversized container count in a window (deferring to `s.claims` for whole-text parity) or parallel part (`whole`).
binary_count_short :: proc "contextless" (s: ^Binary_Piece, whole, i, hl, arg, pair: u64, count_too_large_detail: u8) -> hook.Walk_Result {
	if s != nil && s.more {
		need := max(u64) if arg > (max(u64) - i - hl) >> pair else i + hl + (arg << pair)
		context = runtime.Context{allocator = s.claims.allocator}
		if try_append(&s.claims, [2]u64{i, need}) != nil {
			return hook.walk_result(i, hook.WALK_NO_MEMORY)
		}
		return 0
	}
	if whole > i + hl && arg <= (whole - i - hl) >> pair {
		return 0
	}
	return hook.walk_result(i, u8(tape.Fault_Kind.Truncated), count_too_large_detail)
}

// Shared `judge_item` body for binary hook protocols: scopes `w`'s levels at `d` and runs a hookless walk.
binary_judge_item :: #force_inline proc "contextless" (
	w: ^$W,
	no_hooks_w: ^$NW,
	lo, d, d0, top0: u64,
	$run_fn: proc "contextless" (w: ^NW, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result,
) -> hook.Walk_Result {
	#assert(size_of(W) == size_of(NW))
	saved := hook.levels_scope(w, d)
	regs: hook.Regs
	r := run_fn(no_hooks_w, lo, d0, top0, &regs)
	hook.levels_leave(w, saved)
	return r
}

// Shared `keep_through` body for binary hook protocols: scopes levels, swaps `hooks`/`rooms`, runs inner hook, restores.
binary_keep_through :: #force_inline proc "contextless" (
	w: ^$W,
	inner: ^$IW,
	$Inner: typeid,
	$LAX: bool,
	$C, $IC: hook.Capabilities,
	$of: proc "contextless" (h: rawptr) -> rawptr,
	$run_fn: proc "contextless" (w: ^IW, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result,
	start, d: u64,
	hs: ^hook.Regs,
	d0, top0: u64,
	again: bool,
) -> hook.Walk_Result {
	#assert(size_of(W) == size_of(IW))
	hooks := w.hooks
	saved := hook.levels_scope(w, d)
	inner.hooks = (^Inner)(of(hooks))
	if again {
		when LAX {
			w.steps[0] += 1
		}
	}
	when .Rooms in IC {
		inner.rooms = hook.rooms_end(inner.hooks)
	}
	r := run_fn(inner, start, d0, top0, hs)
	hook.levels_leave(w, saved)
	w.hooks = hooks
	when .Rooms in C {
		w.rooms = hook.rooms_end(hooks)
	}
	return r
}

// Shared `walk_again` body for binary hook protocols: borrows `w` with a small replay stack and exempts `Budget.steps`.
binary_walk_again :: #force_inline proc "contextless" (
	w: ^$W,
	$Level: typeid,
	$REWALK_LEVELS: int,
	$MAX_LEVELS: u64,
	lo: u64,
	regs: ^hook.Regs,
	$run_fn: proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result,
) -> hook.Walk_Result {
	levels: [REWALK_LEVELS]Level = ---
	saved := hook.levels_scope(w, 0)
	when size_of(intrinsics.type_field_type(W, "steps")) > 0 {
		saved_steps := w.steps[0]
		w.steps[0] = max(u64)
	}
	w.stack, w.limit, w.room = raw_data(levels[:]), MAX_LEVELS, u64(REWALK_LEVELS)
	w.depth = hook.held_depth(w.hooks, regs, u64(REWALK_LEVELS))
	r := run_fn(w, lo, 0, 0, regs)
	when size_of(intrinsics.type_field_type(W, "steps")) > 0 {
		w.steps[0] = saved_steps
	}
	hook.levels_leave(w, saved)
	return r
}

// Whether more bytes follow the current window of a piece-streamed record reader.
binary_window_more :: #force_inline proc "contextless" (r: ^tape.Records) -> bool {
	return r.opts.pieces != nil && !r.opts.pieces.last
}

// Common validation and initialization for binary `records_open` (CBOR / MessagePack).
binary_records_init :: proc(
	r: ^tape.Records,
	frame: ^Frame($L),
	src: []u8,
	framing: tape.Framing,
	f: ^tape.Format,
	opts: tape.Options,
	path: []tape.Step,
	release: proc(r: ^tape.Records),
) {
	r.src, r.framing, r.opts, r.path, r.release = src, framing, opts, path, release
	if err := tape.options_refused(f, opts); err != nil {
		r.err, r.at = err, .Done
		return
	}
	if err := tape.records_path_refused(f, framing, path, opts); err != nil {
		r.err, r.at = err, .Done
		return
	}
	if framing != .Concatenated && framing != .Elements && framing != .Members {
		r.err, r.at = tape.Bad_Option{"framing"}, .Done
		return
	}
	if opts.pieces != nil {
		if _, werr := tape.piece_window(opts.pieces, src); werr != nil {
			r.err, r.at = werr, .Done
			return
		}
		r.src = tape.piece_src(src, opts.pieces.from)
	}
	if e := frame_init(frame, path); e != nil {
		r.err, r.at = e, .Done
	}
}

// Common `item_refused` verdict for binary record framing (checks window-more truncation and passed container claims).
@(cold)
binary_item_refused :: proc "contextless" (
	r: ^tape.Records,
	frame: ^Frame($L),
	res: hook.Walk_Result,
	rules: ^tape.Rules,
	count_too_large_detail: u8,
) -> Frame_Step {
	more := binary_window_more(r)
	if more && u8(res) == u8(tape.Fault_Kind.Truncated) {
		return .Wait
	}
	res := res
	for k in 0 ..< frame.depth {
		if lv := frame_level(frame, k); lv.need > u64(len(r.src)) {
			if more {
				return .Wait
			}
			res = hook.walk_result(lv.head, u8(tape.Fault_Kind.Truncated), count_too_large_detail)
			break
		}
	}
	_, r.err, _ = hook.walk_error(res, rules)
	r.at = .Done
	return .Fault
}

// Common record framing for binary streams: fast-paths `.Concatenated`, otherwise drives `frame_path`.
binary_record_frame :: #force_inline proc(
	r: ^$R,
	format: ^tape.Format,
	allocator: runtime.Allocator,
	$get_rules: proc "contextless" () -> ^tape.Rules,
	$NO_ITEM, $COUNT_TOO_LARGE, $TRAILING: u8,
	$open: proc(r: ^R, outer, lv: ^$L, object: bool, depth: u64) -> Frame_Step,
	$child: proc(r: ^R, lv: ^L, object: bool) -> (u64, Frame_Step),
	$walk_item_fn: proc(src: []u8, lo: u64, lax: bool, opts: tape.Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64),
) -> (lo, cut: u64, ok: bool) {
	if r.framing == .Concatenated && r.at != .Done {
		n := u64(len(r.src))
		if r.pos >= n {
			if !binary_window_more(&r.records) {
				r.at = .Done
			}
			return
		}
		return r.pos, n, true
	}
	pass :: proc(r: ^R, outer: ^L, depth: u64, allocator: runtime.Allocator) -> Frame_Step {
		if depth == 0 && len(r.src) == 0 {
			return binary_item_refused(&r.records, &r.frame, hook.walk_result(0, u8(tape.Fault_Kind.Truncated), NO_ITEM), get_rules(), COUNT_TOO_LARGE)
		}
		tagged: u64
		when intrinsics.type_has_field(L, "tagged") {
			tagged = outer.tagged
		}
		none: hook.No_Hooks
		regs: hook.Regs
		ctx := context
		limit := tape.read_depth(r.opts) - depth - tagged
		res, _, left := walk_item_fn(r.src, r.pos, tape.read_lax(r.opts), r.opts, limit, r.steps, &none, &regs, allocator, &ctx)
		if u8(res) != 0 {
			return binary_item_refused(&r.records, &r.frame, res, get_rules(), COUNT_TOO_LARGE)
		}
		r.steps, r.pos = left, u64(res) >> 16
		return .Done
	}
	tail :: proc(r: ^R) -> Frame_Step {
		if r.pos < u64(len(r.src)) {
			return binary_item_refused(&r.records, &r.frame, hook.walk_result(r.pos, u8(tape.Fault_Kind.Bad_Char), TRAILING), get_rules(), COUNT_TOO_LARGE)
		}
		return .Wait if binary_window_more(&r.records) else .Done
	}
	lo, ok = frame_path(r, &r.frame, format, get_rules(), allocator, open, child, pass, tail)
	return lo, u64(len(r.src)), ok
}

// Common `record_walk` for binary record streams: walks one record, re-walks hooklessly if the hook stopped early,
// updates record state, and invokes `take_fn` to advance the enclosing container level.
binary_record_walk :: proc(
	r: ^$R,
	lo: u64,
	tagged: u64,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	rules: ^tape.Rules,
	count_too_large_detail: u8,
	$walk_h: proc "contextless" (src: []u8, lo: u64, opts: tape.Options, limit, steps: u64, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64),
	$walk_none: proc "contextless" (src: []u8, lo: u64, opts: tape.Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64),
	$take_fn: proc(r: ^R),
) -> (walked: Record_Walk) {
	concatenated := r.framing == .Concatenated
	limit := tape.read_depth(r.opts)
	if !concatenated {
		limit -= 1 + u64(len(r.path)) + tagged
	}
	steps := tape.read_steps(r.opts) if concatenated else r.steps
	res, tolerated, left := walk_h(r.src, lo, r.opts, limit, steps, h, regs, allocator, ctx)
	walked.res, walked.tolerated = res, tolerated || r.took
	end := res
	if u8(res) == hook.WALK_STOPPED {
		none: hook.No_Hooks
		none_regs: hook.Regs
		took2: bool
		end, took2, left = walk_none(r.src, lo, r.opts, limit, steps, &none, &none_regs, allocator, ctx)
		walked.tolerated ||= took2
	}
	if u8(end) != 0 {
		_ = binary_item_refused(&r.records, &r.frame, end, rules, count_too_large_detail)
		return
	}
	if !concatenated {
		r.steps = left
		take_fn(r)
	}
	r.took = false
	walked.hi, walked.ok = u64(end) >> 16, true
	r.pos, r.at = walked.hi, .After
	return
}
