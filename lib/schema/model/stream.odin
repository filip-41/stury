// The streaming model load: `Stream_Loader` fills the value during the walk, `Refusing_Loader` wraps it to refuse a
// repeated key, and `load_stream` runs either and falls back to a built document when the walk cannot decide.
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "stury:lib/base/kernel"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
STREAM_NO_LIMIT :: max(u64)
@(private)
STREAM_INLINE_FRAMES :: 16
@(private)
F64_EXACT_INT_MAX :: i64(1) << 53

@(private, rodata)
INT_MIN_TABLE := #partial [Type_Kind]i64{
	.I8 = i64(min(i8)), .I16 = i64(min(i16)), .I32 = i64(min(i32)), .I64 = min(i64),
	.U8 = 0,            .U16 = 0,             .U32 = 0,             .U64 = 0,
}
@(private, rodata)
INT_MAX_TABLE := #partial [Type_Kind]i64{
	.I8 = i64(max(i8)), .I16 = i64(max(i16)), .I32 = i64(max(i32)), .I64 = max(i64),
	.U8 = i64(max(u8)), .U16 = i64(max(u16)), .U32 = i64(max(u32)), .U64 = max(i64),
}

@(private)
Stream_Frame_Kind :: enum u8 { Root, Struct, Slice, Dynamic, Array, Fixed_List, Map, Skipped }

// Zero-padding layout so `[STREAM_INLINE_FRAMES]Stream_Frame = ---` is never zeroed by Odin.
@(private)
Stream_Frame :: struct {
	a, b, c, start_fails, open_at: u64,
	seen:                          Fields_Set,
	key_at:                        u64,
	si:                            ^Struct_Info,
	cur_key:                       string,
	target, data, val_buf:         rawptr,
	count, cap:                    int,
	node_idx, rule_idx:            i32,
	stride:                        u32,
	parent_fi:                     u16,
	kind:                          Stream_Frame_Kind,
	fflags:                        u8,
}
when size_of(uintptr) == 8 { #assert(size_of(Stream_Frame) == 160) }

@(private)
SF_HAS_AFTER :: u8(1)
@(private)
SF_KEY_VALID :: u8(2)
@(private)
SF_KEY_OWNED :: u8(4)

Stream_Loader :: struct {
	base:        [^]u8,
	src_len:     u64,
	frames:      [^]Stream_Frame,
	sp, room:    int,
	plan:        ^Type_Plan,
	expected:    ^hook.Expected_Memo,
	home:        [^]Stream_Frame,
	format:      ^tape.Format,
	sink:        ^Sink,
	validators:  ^Validator_Registry,
	first:       Model_Error,
	policy:      tape.Duplicates,
	oom, fallback, wrote_alloc, has_val, re_ready, rep_ready, keep_root_wide: bool,
	fail_count:  u64,
	budget:      Budget_Tracker,
	re_scratch:  regex.Scratch,
	re_spill:    ^regex.Spill_Arena,
	rep:         Report,
	allocator, scratch: runtime.Allocator,
	ctx:         runtime.Context,
	protocol:    hook.Protocol({.Skips, .Expects}, hook.Unused, hook.Unused, hook.Unused),
}

@(private, rodata)
STREAM_SENTINEL := Stream_Field{expected = {word = NO_KEY}, node = -1, struct_idx = -1, kind = .Invalid}

@(private)
Refuse_Mode :: enum u8 { Active, Skip_Next, Passing, Done }

Refusing_Loader :: struct {
	expected:     ^hook.Expected_Memo,
	loader:       Stream_Loader,
	open_keys:    hook.Open_Keys,
	saved_b, done_saved_b: u64,
	passing, done_sp: int,
	mode:         Refuse_Mode,
	protocol:     hook.Protocol({.Expects}, hook.Unused, hook.Unused, hook.Unused),
}

@(require_results)
load_stream :: #force_inline proc(
	m: ^Model($T), src: []u8, format: ^tape.Format, out: ^T, sink: ^Sink, opts: Load_Opts, walk_opts: $WOpts, allocator: runtime.Allocator,
	$walk: proc "contextless" (src: []u8, opts: WOpts, h: ^Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$walk_refusing: proc "contextless" (src: []u8, opts: WOpts, h: ^Refusing_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$build_fallback: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Error {
	if m == nil || out == nil { return Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_stream_raw(model_view(m), src, format, rawptr(out), sink, opts, walk_opts, allocator, walk, walk_refusing, build_fallback)
}

// Loads through `walk_refusing` when the resolved policy is `.Refuse`, through `walk` otherwise, as the hooks read
// `.Refuse` as "the hook is a `Refusing_Loader`".
@(require_results)
load_stream_raw :: proc(
	mv: Model_View, src: []u8, format: ^tape.Format, out: rawptr, sink: ^Sink, opts: Load_Opts, walk_opts: $WOpts, allocator: runtime.Allocator,
	$walk: proc "contextless" (src: []u8, opts: WOpts, h: ^Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$walk_refusing: proc "contextless" (src: []u8, opts: WOpts, h: ^Refusing_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$build_fallback: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Error {
	if mv.plan == nil || format == nil || out == nil || mv.ti == nil || len(mv.plan.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	policy, ok := resolve_dups(opts.dups, format); if !ok { return Model_Error{kind = .Bad_Option, want = {text = "dups"}} }
	if !mv.plan.can_stream || policy == .Group { return load_via_build_raw(mv.plan, mv.judging, src, out, mv.ti, sink, opts, walk_opts, policy, allocator, build_fallback) }
	if policy == .Refuse { return stream_walk_load(mv, src, format, out, sink, opts, walk_opts, allocator, policy, Refusing_Loader, walk_refusing, build_fallback) }
	return stream_walk_load(mv, src, format, out, sink, opts, walk_opts, allocator, policy, Stream_Loader, walk, build_fallback)
}

@(private, require_results)
stream_walk_load :: #force_no_inline proc(
	mv: Model_View, src: []u8, format: ^tape.Format, out: rawptr, sink: ^Sink, opts: Load_Opts, walk_opts: $WOpts, allocator: runtime.Allocator, policy: tape.Duplicates, $H: typeid,
	$walk: proc "contextless" (src: []u8, opts: WOpts, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$build_fallback: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Error {
	plan, judging, out_ti := mv.plan, mv.judging, mv.ti
	mem.zero(out, out_ti.size)

	rb: hook.Read_Budget; mb: hook.Memory_Budget
	rb_p, mb_p := (^hook.Read_Budget)(rawptr(&rb)), (^hook.Memory_Budget)(rawptr(&mb))
	out_alloc, scr_alloc := allocator, opts.scratch if opts.scratch.procedure != nil else allocator
	if opts.budget.memory > 0 {
		t_opts := tape.Options{budget = opts.budget, scratch = opts.scratch}
		out_alloc = hook.read_budget(rb_p, t_opts, allocator); scr_alloc = hook.scratch(t_opts, out_alloc, mb_p)
	}

	frames: [STREAM_INLINE_FRAMES]Stream_Frame = ---
	spill_buf: [256]u8 = ---; re_spill: regex.Spill_Arena = ---; regex.spill_arena_init(&re_spill, spill_buf[:], scr_alloc)
	from := len(sink.entries) if sink != nil else 0
	saved_truncated := sink.truncated if sink != nil else false

	hk_buf: [size_of(H) / size_of(u64)]u64 = ---
	#assert(size_of(hk_buf) == size_of(H) && align_of(H) <= align_of(u64))
	hk := (^H)(&hk_buf[0])
	h := &hk.loader when H == Refusing_Loader else hk
	h.base, h.src_len, h.frames, h.home, h.sp, h.room = raw_data(src), u64(len(src)), raw_data(frames[:]), raw_data(frames[:]), 1, STREAM_INLINE_FRAMES
	h.plan, h.format, h.sink, h.validators, h.policy = plan, format, sink, opts.validators, policy
	h.first.kind, h.first.owned, h.fail_count = .None, false, 0
	h.oom, h.fallback, h.wrote_alloc, h.re_ready, h.rep_ready, h.keep_root_wide, h.has_val = false, false, false, false, false, false, plan.has_validators
	budget_init(&h.budget, opts.budget); h.re_spill, h.allocator, h.scratch = &re_spill, out_alloc, scr_alloc
	h.ctx = context; h.ctx.allocator = out_alloc; frames[0].kind = .Root
	memo: hook.Expected_Memo = ---; h.expected = &memo
	when H == Refusing_Loader {
		ok_room: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
		hk.expected = &memo
		hook.open_keys_init(&hk.open_keys, ok_room[:], src, format, scr_alloc, &h.ctx)
		hk.saved_b, hk.done_saved_b, hk.passing, hk.done_sp, hk.mode = 0, 0, 0, 0, .Active
	}

	regs := hook.Regs{STREAM_NO_LIMIT, u64(uintptr(&plan.root_field) + size_of(Stream_Field)), u64(uintptr(out))}
	_, walk_err, _ := walk(src, walk_opts, hk, &regs, scr_alloc, &h.ctx)

	when H == Refusing_Loader {
		if walk_err != nil { hook.open_keys_finish(&hk.open_keys) }
		dup_at, dup_err := hk.open_keys.repeat, hk.open_keys.refused
		hook.open_keys_destroy(&hk.open_keys)
	}
	if h.sp > 1 || h.frames != h.home || h.rep_ready || (h.re_ready && h.re_spill.spilled) { stream_cleanup(h) }

	rollback :: #force_no_inline proc(h: ^Stream_Loader, out: rawptr, out_ti: ^runtime.Type_Info, sink: ^Sink, from: int, saved_trunc: bool, out_alloc: runtime.Allocator, trunc_sink: bool) {
		if trunc_sink && sink != nil { if len(sink.entries) > from { resize(&sink.entries, from) }; sink.truncated = saved_trunc }
		error_destroy(h.first, out_alloc)
		if h.wrote_alloc { free_value(out, out_ti, out_alloc) } else { mem.zero(out, out_ti.size) }
	}
	if h.fallback { rollback(h, out, out_ti, sink, from, saved_truncated, out_alloc, true); return load_via_build_raw(plan, judging, src, out, out_ti, sink, opts, walk_opts, policy, allocator, build_fallback) }
	when H == Refusing_Loader {
		if dup_err != nil { rollback(h, out, out_ti, sink, from, saved_truncated, out_alloc, true); return stream_oom_error(&rb, &mb, opts.budget.memory) }
		if dup_at != hook.NO_REPEAT {
			if f, is_f := walk_err.(tape.Fault); walk_err == nil || (is_f && f.at > dup_at) {
				rollback(h, out, out_ti, sink, from, saved_truncated, out_alloc, true)
				if sink != nil { _ = sink_push(sink, .Duplicate_Key, dup_at, nil) }
				return Model_Error{kind = .Duplicate_Key, at = dup_at}
			}
		}
	}
	if walk_err != nil {
		rollback(h, out, out_ti, sink, from, saved_truncated, out_alloc, true)
		if _, is_oom := walk_err.(runtime.Allocator_Error); is_oom && opts.budget.memory > 0 { return stream_oom_error(&rb, &mb, opts.budget.memory) }
		return walk_err
	}
	if sink != nil && len(sink.entries) - from > 1 { order_sink(sink, from) }
	if h.budget.exceeded.kind != .None { rollback(h, out, out_ti, sink, from, saved_truncated, out_alloc, false); return tape.Error(h.budget.exceeded) }
	if h.oom { rollback(h, out, out_ti, sink, from, saved_truncated, out_alloc, false); return stream_oom_error(&rb, &mb, opts.budget.memory) }
	if h.first.kind != .None {
		if h.wrote_alloc && out_alloc.procedure != mem.arena_allocator_proc { free_value(out, out_ti, out_alloc) } else { mem.zero(out, out_ti.size) }
		return h.first
	}
	rebind_allocators(out, out_ti, out_alloc, allocator)
	return nil
}

@(private, cold)
load_via_build_raw :: #force_no_inline proc(
	plan: ^Type_Plan, judging: ^Applied, src: []u8, out: rawptr, out_ti: ^runtime.Type_Info, sink: ^Sink, opts: Load_Opts, walk_opts: $WOpts, policy: tape.Duplicates,
	allocator: runtime.Allocator, $build_fallback: proc(src: []u8, opts: WOpts, a: runtime.Allocator) -> (tape.Document, tape.Error),
) -> Error {
	sc: Scratch_Scope; sp := (^Scratch_Scope)(rawptr(&sc)); scratch_begin(sp, opts, allocator); defer scratch_end(sp)
	room: [SCRATCH_ROOM]u8 = ---; scratch_room(sp, room[:])
	b_opts := walk_opts; b_opts.dups = policy; b_opts.scratch = sp.scratch
	doc, berr := build_fallback(src, b_opts, sp.scratch)
	if berr != nil { return map_build_fault(berr, sink) }
	defer tape.destroy(&doc)
	if len(doc.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "document"}} }
	if doc.partial != nil { return Model_Error{kind = .Unsupported, want = {text = "partial"}} }
	return load_value_scoped_raw(plan, judging, rules.Node_Ref{&doc, tape.ROOT}, out, out_ti, sink, opts, policy, sp, allocator, keys_once = policy == .Refuse)
}

@(private)
stream_oom_error :: proc "contextless" (rb: ^hook.Read_Budget, mb: ^hook.Memory_Budget, mem_limit: u64) -> Error {
	return oob_oom_error(mem_limit > 0 && (rb.main.refused || rb.scratch.refused || mb.refused))
}

@(private)
stream_cleanup :: proc(h: ^Stream_Loader) {
	for i := h.sp - 1; i >= 1; i -= 1 {
		f := &h.frames[i]
		if len(f.seen.wide) > 0 { delete(f.seen.wide, h.scratch) }
		if f.fflags & SF_KEY_OWNED != 0 { delete(f.cur_key, h.scratch) }
		if f.kind == .Fixed_List {
			if f.target != nil {
				tn := &h.plan.nodes[f.node_idx]
				(^int)(uintptr(f.target) + tn.len_offset)^ = min(f.count, tn.count)
			}
		} else if f.kind == .Map {
			if f.fflags & SF_KEY_VALID != 0 {
				tn := &h.plan.nodes[f.node_idx]
				if f.data != nil { free_value(f.data, h.plan.nodes[tn.key_node].ti, h.allocator) }
				if f.val_buf != nil { free_value(f.val_buf, h.plan.nodes[tn.child].ti, h.allocator) }
			}
			if f.data != nil { runtime.mem_free(f.data, h.scratch) }
			if f.val_buf != nil { runtime.mem_free(f.val_buf, h.scratch) }
		} else if (f.kind == .Slice || f.kind == .Dynamic) && f.data != nil {
			ctn := &h.plan.nodes[h.plan.nodes[f.node_idx].child]
			for j in 0 ..< f.count { free_value(rawptr(uintptr(f.data) + uintptr(j) * uintptr(f.stride)), ctn.ti, h.allocator) }
			runtime.mem_free(f.data, h.allocator)
		}
	}
	if h.frames != h.home { runtime.mem_free_with_size(h.frames, h.room * size_of(Stream_Frame), h.scratch) }
	if h.re_ready && h.re_spill.spilled { regex.scratch_destroy(&h.re_scratch) }
	if h.rep_ready { report_destroy(&h.rep) }
}

// ============================================================================
// Refusing hook (dups == .Refuse) + Open_Keys duplicate checker
// ============================================================================

@(private)
stream_sentinel_b :: #force_inline proc "contextless" () -> u64 { return u64(uintptr(&STREAM_SENTINEL)) }

@(private)
refusing_done_mark :: #force_inline proc "contextless" (h: ^Refusing_Loader, s: hook.Regs, sent: u64) -> hook.Regs #no_bounds_check {
	r := s; sf := (^Stream_Field)(uintptr(s.b) - size_of(Stream_Field)); f := &h.loader.frames[h.done_sp]
	if sf.field_idx < 63 {
		bit := u64(1) << uint(sf.field_idx); f.seen.bits[0] |= bit
		if (f.seen.bits[0] & (bit << 1)) != 0 || ((^Stream_Field)(uintptr(r.b))).kind == .Invalid { r.b = sent }
	} else {
		_ = stream_mark_seen_hi(&h.loader, f, int(sf.field_idx))
		if fields_set_has(f.seen, int(sf.field_idx) + 1) || ((^Stream_Field)(uintptr(r.b))).kind == .Invalid { r.b = sent }
	}
	return r
}

refusing_loader_hook :: #force_inline proc "contextless" (
	h: ^Refusing_Loader, s: hook.Regs, t: tape.Token,
	$number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number,
) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.mode == .Active {
		if t.role == .Value {
			if t.kind >= .Array { hook.open_keys_token(&h.open_keys, t) }
			r, act := stream_loader_hook(&h.loader, s, t, number)
			if act == .Next { return r, .Next }
			if act == .Skip {
				if t.kind == .Object || t.kind == .Array { h.saved_b, h.passing, h.mode, r.b = r.b, 1, .Passing, stream_sentinel_b() }
				return r, .Next
			}
			if h.loader.fallback || h.loader.oom || h.loader.budget.exceeded.kind != .None { return r, .Stop }
			h.mode, h.done_sp = .Done, h.loader.sp - 1; sent := stream_sentinel_b()
			if t.kind == .Object || t.kind == .Array {
				h.done_saved_b = r.b if (h.done_sp > 0 && h.loader.frames[h.done_sp].kind == .Struct && ((^Stream_Field)(uintptr(r.b))).kind != .Invalid) else sent
				r.b = sent
			} else if t.kind == .End || h.done_sp == 0 || h.loader.frames[h.done_sp].kind != .Struct || ((^Stream_Field)(uintptr(r.b))).kind == .Invalid {
				r.b, h.done_saved_b = sent, sent
			} else { h.done_saved_b = r.b }
			return r, .Next
		}
		if t.role == .Key {
			sf := (^Stream_Field)(uintptr(s.b))
			if hook.expected_hit(&h.loader, sf, t, h.loader.base, h.loader.src_len, stream_key_rest) {
				if pf := &h.loader.frames[h.loader.sp - 1]; sf.field_idx < 64 && (pf.seen.bits[0] & (u64(1) << uint(sf.field_idx))) == 0 {
					r := s; r.b += size_of(Stream_Field); return r, .Next
				}
			}
			return refusing_key_slow(h, s, t)
		}
		return s, .Next
	}
	if h.mode == .Done {
		if t.role == .Value {
			sent := stream_sentinel_b()
			if t.kind < .Array { return refusing_done_mark(h, s, sent) if (int(h.open_keys.depth) == h.done_sp && s.b != sent) else s, .Next }
			if t.kind == .End {
				hook.open_keys_token(&h.open_keys, t)
				if int(h.open_keys.depth) == h.done_sp { return {s.a, h.done_saved_b, s.c}, .Next }
				if int(h.open_keys.depth) < h.done_sp { h.done_sp, h.done_saved_b = int(h.open_keys.depth), sent; return {s.a, sent, s.c}, .Next }
				return s, .Next
			}
			r := s
			if int(h.open_keys.depth) == h.done_sp { if s.b != sent { r = refusing_done_mark(h, s, sent) }; h.done_saved_b, r.b = r.b, sent }
			hook.open_keys_token(&h.open_keys, t)
			return r, .Next
		}
		if t.role == .Key {
			if int(h.open_keys.depth) <= h.done_sp && h.open_keys.depth > 0 {
				refusing_done_key(h, t); sent := stream_sentinel_b(); h.done_saved_b = sent
				return {s.a, sent, s.c}, .Next
			}
			hook.open_keys_token(&h.open_keys, t)
		}
		return s, .Next
	}
	if h.mode == .Skip_Next {
		if t.role == .Value {
			if t.kind >= .Array { hook.open_keys_token(&h.open_keys, t) }
			if t.kind == .Object || t.kind == .Array { h.passing, h.mode = 1, .Passing; return s, .Next }
			h.mode = .Active; return {s.a, h.saved_b, s.c}, .Next
		}
		return s, .Next
	}
	if t.role == .Key { hook.open_keys_token(&h.open_keys, t) } else if t.role == .Value && t.kind >= .Array {
		hook.open_keys_token(&h.open_keys, t)
		if t.kind == .End {
			h.passing -= 1
			if h.passing == 0 {
				h.mode = .Active; ret := hook.Regs{s.a, h.saved_b, s.c}
				if pf := &h.loader.frames[h.loader.sp - 1]; pf.kind == .Map && pf.fflags & SF_KEY_VALID != 0 { return stream_map_finish_entry(&h.loader, ret) }
				return ret, .Next
			}
		} else { h.passing += 1 }
	}
	return s, .Next
}

@(private, cold)
refusing_key_slow :: #force_no_inline proc "contextless" (h: ^Refusing_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	f := &h.loader.frames[h.loader.sp - 1]; sent := stream_sentinel_b()
	if f.kind != .Struct { hook.open_keys_token(&h.open_keys, t) }
	r, act := stream_key_miss(&h.loader, s, t)
	if f.kind == .Struct && act == .Next {
		sf := (^Stream_Field)(uintptr(r.b) - size_of(Stream_Field))
		if fields_set_has(f.seen, int(sf.field_idx)) {
			hook.open_keys_repeat(&h.open_keys, t)
			h.saved_b, h.mode = s.b, .Skip_Next
			return {s.a, sent, s.c}, .Next
		}
		return r, .Next
	}
	if f.kind == .Struct { hook.open_keys_token(&h.open_keys, t) }
	if act == .Skip { h.saved_b, h.mode = s.b, .Skip_Next; return {s.a, sent, s.c}, .Next }
	if act == .Stop {
		if h.loader.fallback || h.loader.oom || h.loader.budget.exceeded.kind != .None { return r, .Stop }
		h.mode, h.done_sp, h.done_saved_b = .Done, h.loader.sp - 1, sent
		return {r.a, sent, r.c}, .Next
	}
	return r, .Next
}

@(private, cold)
refusing_done_key :: #force_no_inline proc "contextless" (h: ^Refusing_Loader, t: tape.Token) #no_bounds_check {
	if f := &h.loader.frames[h.open_keys.depth]; f.kind == .Struct {
		key, owned, ok := "", false, true; buf: [128]u8 = ---
		if t.spelling & tape.SPELLING_DECODE == 0 { key = string(h.loader.base[t.lo:][:t.n]) } else { context = h.loader.ctx; key, owned, ok = stream_decode_token_text(&h.loader, t, buf[:]) }
		defer if owned { context = h.loader.ctx; delete(key, h.loader.scratch) }
		if ok {
			if fi := struct_find_field(f.si, key); fi >= 0 && .Read_Only not_in f.si.fields[fi].flags {
				if !stream_mark_seen_hi(&h.loader, f, fi) { hook.open_keys_repeat(&h.open_keys, t) }
				return
			}
		}
	}
	hook.open_keys_token(&h.open_keys, t)
}

// ============================================================================
// Hot streaming hook (`Stream_Loader`)
// ============================================================================

// Registers: `a` is `STREAM_NO_LIMIT` in a struct and the end of the element buffer in a list (0 in a map and before
// a list's first element), `b` is one `Stream_Field` past the expected one, and `c` is the struct's base or the next
// element's slot, so an element stores inline until `c` reaches `a`.
stream_loader_hook :: #force_inline proc "contextless" (
	h: ^Stream_Loader, s: hook.Regs, t: tape.Token,
	$number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number,
) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	if t.role == .Key {
		if hook.expected_hit(h, (^Stream_Field)(uintptr(s.b)), t, h.base, h.src_len, stream_key_rest) { s.b += size_of(Stream_Field); return s, .Next }
		return stream_key_miss(h, s, t)
	}
	if t.role != .Value { return s, .Next }
	if t.kind == .End {
		h.sp -= 1; f := &h.frames[h.sp]
		if f.kind == .Struct {
			si := f.si
			if (si.req_mask0 & ~f.seen.bits[0]) == 0 && (si.def_mask0 & ~f.seen.bits[0]) == 0 && !si.has_req_hi && !si.has_def_hi && !si.has_fields_set && len(si.validators) == 0 && f.fflags & SF_HAS_AFTER == 0 && len(f.seen.wide) == 0 {
				h.budget.depth -= 1 + u32(f.fflags >> 3); ret := hook.Regs{f.a, f.b, f.c}
				if h.frames[h.sp - 1].kind == .Map { return stream_map_finish_entry(h, ret) }
				return ret, .Next
			}
		}
		return stream_close(h, f, t)
	}
	if h.budget.limit.nodes > 0 {
		h.budget.nodes += 1; if h.budget.nodes > h.budget.limit.nodes { h.budget.exceeded = {at = t.lo, kind = .Nodes}; return s, .Stop }
	}
	sf := (^Stream_Field)(uintptr(s.b) - size_of(Stream_Field))
	dest: uintptr
	if s.a != STREAM_NO_LIMIT {
		if s.c < s.a {
			f := &h.frames[h.sp - 1]; dest = uintptr(s.c); s.c += u64(f.stride); f.count += 1
		} else {
			ok, act := stream_container_elem(h, &s, t, &dest)
			if !ok { return s, act }
		}
	} else {
		if .Is_Root not_in sf.flags {
			pf := &h.frames[h.sp - 1]; fi := sf.field_idx
			if fi < 63 {
				bit := u64(1) << uint(fi)
				if pf.seen.bits[0] & bit != 0 { return stream_dup_field(h, s, t) }
				pf.seen.bits[0] |= bit
				if pf.seen.bits[0] & (bit << 1) != 0 { s.b = stream_sentinel_b() }
			} else {
				if !stream_mark_seen_hi(h, pf, int(fi)) { return stream_dup_field(h, s, t) }
				if fields_set_has(pf.seen, int(fi) + 1) { s.b = stream_sentinel_b() }
			}
		}
		dest = uintptr(s.c) + uintptr(sf.offset)
	}

	#partial switch t.kind {
	case .String:
		if sf.kind != .String { return stream_indirect(h, s, t, sf, dest) }
		if t.spelling & tape.SPELLING_DECODE != 0 { return stream_string_decoded(h, s, t, sf, dest) }
		if sf.rule_idx > 0 {
			leaf := &h.plan.leaves[sf.rule_idx - 1]
			if leaf.pattern != nil {
				if !stream_string_regex_and_copy(h, sf, leaf, dest, t) {
					if stream_stopped(h) { return s, .Stop }
					if h.frames[h.sp - 1].kind == .Map { return stream_map_finish_entry(h, s) }
					return s, .Next
				}
			} else {
				str := string(h.base[t.lo:][:t.n]); fails: rules.Failures
				if leaf.min_length > 0 || leaf.max_length < max(u64) {
					n := u64(t.n) if t.spelling & tape.SPELLING_ASCII != 0 else u64(kernel.count_chars(transmute([]u8)str))
					if n < leaf.min_length { fails += {.Too_Short} }
					if n > leaf.max_length { fails += {.Too_Long} }
				}
				if (leaf.formats != {} || fails != {}) && !stream_check_string_report(h, sf, leaf, str, fails, t.lo) {
					if stream_stopped(h) { return s, .Stop }
					if s.c >= s.a && h.frames[h.sp - 1].kind == .Map { return stream_map_finish_entry(h, s) }
					return s, .Next
				}
				if (h.first.kind == .None || h.has_val) && t.n > 0 && !stream_copy_string(h, dest, t.lo, t.n) { return s, .Stop }
			}
		} else if (h.first.kind == .None || h.has_val) && t.n > 0 && !stream_copy_string(h, dest, t.lo, t.n) { return s, .Stop }
	case .Number:
		if sf.kind == .I64 {
			n := number(h.base[:h.src_len], t); if n.kind != .Int { return stream_number_cold(h, s, t, sf, dest) }
			v := i64(n.bits); (^i64)(dest)^ = v
			if sf.rule_idx > 0 {
				leaf := &h.plan.leaves[sf.rule_idx - 1]
				if !leaf.fast { return stream_number_leaf_cold(h, s, t, sf, v) }
				if (leaf.minimum.set && (v < leaf.minimum.int || (v == leaf.minimum.int && leaf.minimum.exclusive))) ||
				   (leaf.maximum.set && (v > leaf.maximum.int || (v == leaf.maximum.int && leaf.maximum.exclusive))) { return stream_number_fail(h, s, t, sf, v) }
			}
		} else if sf.kind == .F64 {
			n := number(h.base[:h.src_len], t); fv: f64
			if n.kind == .Float { fv = transmute(f64)n.bits; if ((n.bits >> 52) & 0x7FF) == 0x7FF { return stream_number_cold(h, s, t, sf, dest) } } else if n.kind == .Int && (n.bits != 0 || t.n == 1) { fv = f64(i64(n.bits)) } else { return stream_number_cold(h, s, t, sf, dest) }
			(^f64)(dest)^ = fv
			if sf.rule_idx > 0 {
				leaf := &h.plan.leaves[sf.rule_idx - 1]
				if !(leaf.fast && leaf.minimum.int >= -F64_EXACT_INT_MAX && leaf.minimum.int <= F64_EXACT_INT_MAX && leaf.maximum.int >= -F64_EXACT_INT_MAX && leaf.maximum.int <= F64_EXACT_INT_MAX) ||
				   (leaf.minimum.set && fv <= f64(leaf.minimum.int)) || (leaf.maximum.set && fv >= f64(leaf.maximum.int)) {
					return stream_f64_leaf_cold(h, s, t, sf, fv)
				}
			}
		} else if sf.kind >= .I8 && sf.kind <= .U64 {
			n := number(h.base[:h.src_len], t); v := i64(n.bits)
			if n.kind != .Int || v < INT_MIN_TABLE[sf.kind] || v > INT_MAX_TABLE[sf.kind] { return stream_number_cold(h, s, t, sf, dest) }
			stream_store_int(dest, n.bits, (u8(sf.kind) - u8(Type_Kind.I8)) & 3)
			if sf.rule_idx > 0 {
				leaf := &h.plan.leaves[sf.rule_idx - 1]
				if !leaf.fast { return stream_number_leaf_cold(h, s, t, sf, v) }
				if (leaf.minimum.set && (v < leaf.minimum.int || (v == leaf.minimum.int && leaf.minimum.exclusive))) ||
				   (leaf.maximum.set && (v > leaf.maximum.int || (v == leaf.maximum.int && leaf.maximum.exclusive))) { return stream_number_fail(h, s, t, sf, v) }
			}
		} else { return stream_indirect(h, s, t, sf, dest) }
	case .True, .False:
		if sf.kind != .Bool { return stream_indirect(h, s, t, sf, dest) }
		(^bool)(dest)^ = t.kind == .True
	case .Object:
		if sf.kind != .Struct { return stream_indirect(h, s, t, sf, dest) }
		if h.budget.depth + 1 > h.budget.max_depth { h.budget.exceeded = {at = t.lo, kind = .Depth}; return s, .Stop }
		if h.sp == h.room && !stream_frames_grow(h) { h.oom = true; return s, .Stop }
		h.budget.depth += 1; si := &h.plan.structs[sf.struct_idx]; f := &h.frames[h.sp]; h.sp += 1
		f.a, f.b, f.c, f.kind, f.node_idx, f.si, f.seen, f.target, f.open_at, f.start_fails = s.a, s.b, s.c, .Struct, sf.node, si, {}, rawptr(dest), t.lo, h.fail_count
		f.fflags, f.parent_fi = SF_HAS_AFTER if .Has_After in sf.flags else 0, sf.field_idx
		return {STREAM_NO_LIMIT, u64(uintptr(raw_data(si.stream_fields))), u64(dest)}, .Next
	case: return stream_indirect(h, s, t, sf, dest)
	}
	if .Has_After in sf.flags && !stream_run_field_after(h, sf, dest, t.lo) { return s, .Stop }
	if s.c >= s.a && h.frames[h.sp - 1].kind == .Map { return stream_map_finish_entry(h, s) }
	return s, .Next
}

@(private = "file")
stream_store_int :: #force_inline proc "contextless" (dest: uintptr, v: u64, log2_size: u8) {
	switch log2_size {
	case 0: (^u8)(dest)^ = u8(v)
	case 1: (^u16)(dest)^ = u16(v)
	case 2: (^u32)(dest)^ = u32(v)
	case:   (^u64)(dest)^ = v
	}
}

@(private, cold)
stream_key_rest :: #force_no_inline proc "contextless" (h: ^Stream_Loader, k: ^Stream_Field, p: [^]u8, n: u64) -> bool #no_bounds_check {
	return string(p[8:n - 8]) == h.frames[h.sp - 1].si.fields[k.field_idx].name[8:n - 8]
}

// With no sink a failure ends the walk, except under `.Last`, where a later repeat of a key may replace the failed value
// and send the load to the built document.
@(private)
stream_stopped :: #force_inline proc "contextless" (h: ^Stream_Loader) -> bool { return h.oom || h.budget.exceeded.kind != .None || (h.sink == nil && h.first.kind != .None && h.policy != .Last) }

@(private)
stream_alloc_str :: #force_inline proc "contextless" (h: ^Stream_Loader, dest: uintptr, src: [^]u8, n: int) -> bool #no_bounds_check {
	if h.allocator.procedure == mem.arena_allocator_proc {
		ar := (^mem.Arena)(h.allocator.data); off := ar.offset
		if off <= len(ar.data) && n <= len(ar.data) - off {
			p := raw_data(ar.data)[off:]; ar.offset = off + n; if ar.offset > ar.peak_used { ar.peak_used = ar.offset }
			kernel.copy_short(p, src, n); (^runtime.Raw_String)(dest)^ = {p, n}; h.wrote_alloc = true; return true
		}
	}
	return stream_alloc_str_slow(h, dest, src, n)
}

@(private)
stream_string_regex_and_copy :: #force_no_inline proc "contextless" (h: ^Stream_Loader, sf: ^Stream_Field, leaf: ^rules.Leaf, dest: uintptr, t: tape.Token) -> bool #no_bounds_check {
	context = h.ctx
	str := string(h.base[t.lo:][:t.n]); fails: rules.Failures
	if leaf.min_length > 0 || leaf.max_length < max(u64) {
		n := u64(t.n) if t.spelling & tape.SPELLING_ASCII != 0 else u64(kernel.count_chars(transmute([]u8)str))
		if n < leaf.min_length { fails += {.Too_Short} }; if n > leaf.max_length { fails += {.Too_Long} }
	}
	if !stream_ensure_re(h) { return false }
	found, rerr := regex.search(leaf.pattern, str, 0, nil, &h.re_scratch, 0)
	if rerr.kind != .None { fails += {.Pattern_Undecided} } else if !found { fails += {.No_Match} }
	if (leaf.formats != {} || fails != {}) && !stream_check_string_report(h, sf, leaf, str, fails, t.lo) { return false }
	if (h.first.kind == .None || h.has_val) && t.n > 0 && !stream_alloc_str(h, dest, h.base[t.lo:], int(t.n)) { return false }
	return true
}

@(private)
stream_copy_string :: #force_inline proc "contextless" (h: ^Stream_Loader, dest: uintptr, lo: u64, n: u32) -> bool #no_bounds_check {
	return stream_alloc_str(h, dest, h.base[lo:], int(n))
}

// ============================================================================
// Cold paths: key miss, container open/close, rare scalars, errors, validators
// ============================================================================

