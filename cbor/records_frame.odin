package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Framed CBOR record stepping (`.Elements`, `.Members`) and slow-path per-record walks.

@(private)
Path_Level :: struct {
	using level: build.Frame_Level,
	left:        u64,
	tagged:      u64,
	key:         [2]u64,
	base:        u64,
	head, need:  u64,
}

@(private)
records_release :: proc(r: ^tape.Records) {
	build.frame_free(&container_of(r, Records, "records").frame)
}

@(private)
record_frame :: #force_inline proc(r: ^Records, $S: Spec, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	get_rules :: #force_inline proc "contextless" () -> ^tape.Rules { return &RULES }
	open :: proc(r: ^Records, outer, lv: ^Path_Level, object: bool, depth: u64) -> build.Frame_Step {
		return frame_open(r, outer, lv, object, depth, S)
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
frame_open :: proc "contextless" (r: ^Records, outer, lv: ^Path_Level, object: bool, depth: u64, $S: Spec) -> build.Frame_Step {
	n := u64(len(r.src))
	at := r.pos
	tags: u64
	for at < n && r.src[at] >> 5 == 6 {
		tags += 1
		if r.src[at] & 31 > 27 {
			return .Other
		}
		tag, hl, read := read_head(r.src, at, r.src[at] & 31)
		if !read || tag >= 2 && tag <= 5 || S != .Cbor && !shortest(r.src[at] & 31, tag) || at + hl < n && tag_content_fault(r.src, at + hl, tag) != NO_FAULT {
			return .Other
		}
		at += hl
	}
	if at >= n || depth + 1 + outer.tagged + tags > tape.read_depth(r.opts) || r.steps <= 1 {
		return .Other
	}
	b := r.src[at]
	major := u8(5 if object else 4)
	if b >> 5 != major || b & 31 > 27 && (b & 31 != 31 || S != .Cbor) {
		return .Other
	}
	if b & 31 == 31 {
		lv.left, at = INDEF_COUNT, at + 1
	} else {
		arg, hl, read := read_head(r.src, at, b & 31)
		if !read || S != .Cbor && !shortest(b & 31, arg) {
			return .Other
		}
		if arg > (n - at - hl) >> (major - 4) {
			if !lv.passing || !binary.window_more(&r.records) {
				return .Other
			}
			lv.head, lv.need = at, max(u64) if arg > (max(u64) - at - hl) >> (major - 4) else at + hl + (arg << (major - 4))
		}
		lv.left, at = arg, at + hl
	}
	lv.tagged, lv.base = outer.tagged + tags, outer.key[1] if r.opts.pieces != nil else 0
	lv.key = {lv.base, lv.base}
	r.steps -= 1
	r.pos = at
	return .Done
}

@(private = "file")
frame_child :: #force_inline proc(r: ^Records, lv: ^Path_Level, object: bool, $S: Spec) -> (u64, build.Frame_Step) {
	n := u64(len(r.src))
	if lv.left == 0 {
		return r.pos, .End
	}
	if lv.left == INDEF_COUNT {
		if r.pos >= n {
			return 0, item_refused(r, fault(n, .Truncated))
		}
		if r.src[r.pos] == 0xff {
			return r.pos + 1, .End
		}
	}
	next := Path_Level{left = lv.left, key = lv.key}
	at := r.pos
	if object {
		s: build.Frame_Step
		if at, s = frame_key(r, &next, S); s != .Done {
			return 0, s
		}
	}
	if next.left != INDEF_COUNT {
		next.left -= 1
	}
	if !lv.passing && lv == build.frame_level(&r.frame, len(r.path)) {
		r.next = next
	} else {
		level_take(r, lv, &next, S)
	}
	return at, .Done
}

@(private = "file")
level_take :: #force_inline proc(r: ^Records, lv: ^Path_Level, next: ^Path_Level, $S: Spec) {
	lv.left, lv.key = next.left, next.key
	when S >= .Deterministic {
		if held := held_bytes(r) if r.opts.pieces != nil else nil; held != nil && lv.key[0] != lv.base {
			copy(held[lv.base:], held[lv.key[0]:lv.key[1]])
			lv.key = {lv.base, lv.base + lv.key[1] - lv.key[0]}
		}
	}
}

@(private = "file", cold)
item_refused :: proc "contextless" (r: ^Records, res: hook.Walk_Result) -> build.Frame_Step {
	return binary.item_refused(&r.records, &r.frame, res, &RULES, DETAILS)
}

@(private = "file")
held_bytes :: proc(r: ^Records) -> ^[dynamic]u8 {
	p := r.opts.pieces
	s, err := hook.piece_state(p, hook.Piece_State)
	if err != nil {
		return nil
	}
	if s.names.allocator.procedure == nil {
		s.names.allocator = p.allocator
	}
	return &s.names
}

@(private = "file")
key_hold :: proc(r: ^Records, lv: ^Path_Level, lo, hi: u64, $S: Spec) -> hook.Walk_Result {
	held := held_bytes(r)
	want := int(lv.key[1])
	if held == nil || resize(held, want) != nil || len(held^) < want {
		return hook.walk_result(lo, hook.WALK_NO_MEMORY)
	}
	span := r.src[lo:hi]
	if n_app, err := append(held, ..span); err != nil || n_app < len(span) {
		return hook.walk_result(lo, hook.WALK_NO_MEMORY)
	}
	key := [2]u64{lv.key[1], lv.key[1] + hi - lo}
	if lv.key[1] > lv.key[0] && !key_before(held[:], lv.key, key, S) {
		return hook.Walk_Result(lo << 16 | u64(key_fault(held[:], lv.key, key[0], key[1], r.opts.dups == .Refuse)) & 0xffff)
	}
	lv.key = key
	return 0
}

@(private = "file")
frame_key :: proc(r: ^Records, lv: ^Path_Level, $S: Spec) -> (u64, build.Frame_Step) {
	if r.steps == 0 {
		return 0, item_refused(r, hook.walk_result(r.pos, hook.WALK_STEPS))
	}
	h: binary.Member_Key
	regs: hook.Regs
	levels: [2]Level(S)
	w: Walk(S, binary.Member_Key, false, hook.NO_HOOKS_CAPS)
	walk_init(&w, r.src, &h, raw_data(levels[:]), 2, 2, r.opts)
	w.depth = 2
	res := run(&w, r.pos, 1, FLAG_OBJECT | 2, &regs, binary.member_key_hook)
	if u8(res) != hook.WALK_STOPPED {
		return 0, item_refused(r, res if u8(res) != 0 else fault(u64(res) >> 16, .Truncated))
	}
	end := u64(res) >> 16
	when S >= .Deterministic {
		if r.opts.pieces != nil {
			if e := key_hold(r, lv, r.pos, end, S); e != 0 {
				return 0, item_refused(r, e)
			}
		} else if !keys_ordered(r.src, &lv.key, r.pos, end, S) {
			return 0, item_refused(r, key_fault(r.src, lv.key, r.pos, end, r.opts.dups == .Refuse))
		}
	}
	r.key, r.took = h.key, w.tolerated
	return end, .Done
}

@(private)
record_walk :: #force_inline proc(r: ^Records, $S: Spec, $LAX: bool, lo: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> build.Record_Walk {
	when !LAX {
		if r.framing == .Concatenated && r.opts.pieces == nil {
			C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
			limit := tape.read_depth(r.opts)
			stack: [WALK_LEVELS]Level(S) = ---
			w: Walk(S, H, false, C)
			walk_init(&w, r.src, h, raw_data(stack[:]), min(limit, MAX_LEVELS), WALK_LEVELS, r.opts)
			w.allocator, w.ctx = allocator, ctx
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
			if intrinsics.expect(w.owned, false) {
				hook.levels_free(&w)
			}
			walked := build.Record_Walk{res = res, tolerated = w.tolerated}
			end := res
			if intrinsics.expect(u8(res) == hook.WALK_STOPPED, false) {
				none: hook.No_Hooks
				none_regs: hook.Regs
				end2, took2, _ := walk_item(r.src, lo, S, false, r.opts, limit, 0, &none, &none_regs, allocator, ctx, hook.no_hook)
				end = end2
				walked.tolerated ||= took2
			}
			if intrinsics.expect(u8(end) != 0, false) {
				_ = binary.item_refused(&r.records, &r.frame, end, &RULES, DETAILS)
				return walked
			}
			walked.hi, walked.ok = u64(end) >> 16, true
			r.pos, r.at = walked.hi, .After
			return walked
		}
	}
	return record_walk_slow(r, S, LAX, lo, h, regs, allocator, ctx, on)
}

@(private = "file")
record_walk_slow :: #force_no_inline proc(r: ^Records, $S: Spec, $LAX: bool, lo: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> build.Record_Walk {
	tagged := u64(0) if r.framing == .Concatenated else build.frame_level(&r.frame, len(r.path)).tagged
	walk_h :: proc "contextless" (src: []u8, lo: u64, opts: Options, limit, steps: u64, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64) {
		return walk_item(src, lo, S, LAX, opts, limit, steps, h, regs, a, ctx, on)
	}
	walk_none :: proc "contextless" (src: []u8, lo: u64, opts: Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64) {
		return walk_item(src, lo, S, LAX, opts, limit, steps, h, regs, a, ctx, hook.no_hook)
	}
	take :: proc(r: ^Records) {
		level_take(r, build.frame_level(&r.frame, len(r.path)), &r.next, S)
	}
	return binary.record_walk(r, lo, tagged, h, regs, allocator, ctx, &RULES, DETAILS, walk_h, walk_none, take)
}
