package binary

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Hook-protocol wrappers, count-short deferral, SIMD leaf scans, and record framing for binary formats.

// Format-specific fault detail codes shared across streaming pieces, records, and parallel binary walks.
Detail_Codes :: struct {
	no_item:         u8,
	count_too_large: u8,
	trailing:        u8,
}

// Whether the text string key of `n` bytes at `q` of `src` matches the expected key at `b` for a `.Expects` hook.
// Precondition: `q + n <= u64(len(src))`.
expected_text :: #force_inline proc "contextless" (b: u64, src: []u8, q, n: u64) -> bool #no_bounds_check {
	e := (^hook.Expected_Key)(uintptr(b))
	if e.word != tape.key_word(n) || q + 8 > u64(len(src)) {
		return false
	}
	p := raw_data(src)[q:]
	if n <= 8 {
		return (kernel.load8(p) ~ e.head) & e.tail == 0
	}
	return n <= 16 && kernel.load8(p) == e.head && kernel.load8(p[n - 8:]) == e.tail
}

// Loads `n` (`0 < n < 16`) bytes within `src[:n]` and zero-pads remaining lanes. Little-endian only.
@(require_results)
short_block :: #force_inline proc "contextless" (src: [^]u8, n: int) -> #simd[16]u8 #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("binary.short_block requires little-endian")
	}
	low, high := u64(0), u64(0)
	switch {
	case n > 8:
		low = u64(intrinsics.unaligned_load((^u64le)(src)))
		high = u64(intrinsics.unaligned_load((^u64le)(src[n - 8:]))) >> (8 * u64(16 - n))
	case n == 8:
		low = u64(intrinsics.unaligned_load((^u64le)(src)))
	case n >= 4:
		low = u64(intrinsics.unaligned_load((^u32le)(src))) | u64(intrinsics.unaligned_load((^u32le)(src[n - 4:]))) << (8 * u64(n - 4))
	case n > 0:
		mid := n / 2
		low = u64(src[0]) | u64(src[mid]) << (8 * u64(mid)) | u64(src[n - 1]) << (8 * u64(n - 1))
	}
	return transmute(#simd[16]u8)[2]u64{low, high}
}

// Walks `src` as a single binary item, refusing empty input and trailing bytes with `codes`.
walk_text :: #force_inline proc "contextless" (
	$W, $L: typeid, $WALK_LEVELS: int, $MAX_LEVELS: u64, $LAX: bool,
	src: []u8, opts: tape.Options, rules: ^tape.Rules, codes: Detail_Codes,
	h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context,
	$init_fn: proc "contextless" (w: ^W, src: []u8, h: ^H, stack: [^]L, limit, room: u64, opts: tape.Options),
	$run_fn: proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result,
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	if len(src) == 0 {
		return 0, tape.Fault{rules = rules, kind = .Truncated, detail = codes.no_item}, false
	}
	r, took, _ := walk_item(W, L, WALK_LEVELS, MAX_LEVELS, LAX, src, 0, opts, tape.read_depth(opts), tape.read_steps(opts), h, regs, allocator, ctx, init_fn, run_fn)
	if u8(r) == 0 && u64(r) >> 16 < u64(len(src)) {
		r = hook.walk_result(u64(r) >> 16, u8(tape.Fault_Kind.Bad_Char), codes.trailing)
	}
	at, e, _ := hook.walk_error(r, rules)
	return at, e, took
}

// Shared `walk_item` shell for binary formats: sets up stack levels, step budget, rooms/walk hooks, runs one item, and tears down.
walk_item :: #force_inline proc "contextless" (
	$W, $L: typeid,
	$WALK_LEVELS: int,
	$MAX_LEVELS: u64,
	$LAX: bool,
	src: []u8,
	lo: u64,
	opts: tape.Options,
	limit, steps: u64,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$init_fn: proc "contextless" (w: ^W, src: []u8, h: ^H, stack: [^]L, limit, room: u64, opts: tape.Options),
	$run_fn: proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result,
) -> (r: hook.Walk_Result, tolerated: bool, left: u64) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	stack: [WALK_LEVELS]L = ---
	w: W
	init_fn(&w, src, h, raw_data(stack[:]), min(limit, MAX_LEVELS), u64(WALK_LEVELS), opts)
	w.allocator, w.ctx = allocator, ctx
	when LAX {
		w.steps[0] = steps
	}
	w.depth = hook.held_depth(h, regs, min(w.limit, u64(WALK_LEVELS)))
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	when .Walk in C {
		h.walk = &w
	}
	r = run_fn(&w, lo, 0, 0, regs)
	when .Walk in C {
		h.walk = nil
	}
	when LAX {
		r = hook.steps_result(r, w.steps[0])
		left = w.steps[0]
	} else {
		left = steps
	}
	if w.owned {
		hook.levels_free(&w)
	}
	return r, w.tolerated, left
}

// Hook used by binary record framing to capture a single map member key token and stop immediately.
Member_Key :: struct {
	protocol: hook.Protocol(hook.NO_HOOKS_CAPS, hook.Unused, hook.Unused, hook.Unused),
	key:      tape.Token,
}

member_key_hook :: #force_inline proc "contextless" (h: ^Member_Key, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.key = t
	return s, .Stop
}

// Handles an oversized container count in a window (deferring to `s.claims` for whole-text parity) or parallel part (`whole`).
count_short :: proc "contextless" (s: ^Piece, whole, i, hl, arg, pair: u64, codes: Detail_Codes) -> hook.Walk_Result {
	if s != nil && s.more {
		need := max(u64) if arg > (max(u64) - i - hl) >> pair else i + hl + (arg << pair)
		context = runtime.Context{allocator = s.claims.allocator}
		if build.try_append(&s.claims, [2]u64{i, need}) != nil {
			return hook.walk_result(i, hook.WALK_NO_MEMORY)
		}
		return 0
	}
	if whole > i + hl && arg <= (whole - i - hl) >> pair {
		return 0
	}
	return hook.walk_result(i, u8(tape.Fault_Kind.Truncated), codes.count_too_large)
}

// Shared `judge_item` body for binary hook protocols: scopes `w`'s levels at `d` and runs a hookless walk.
judge_item :: #force_inline proc "contextless" (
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
keep_through :: #force_inline proc "contextless" (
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
	when LAX {
		if again {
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
walk_again :: #force_inline proc "contextless" (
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

// Refunds one step in `w.steps` when `W` tracks `Budget.steps` (before re-entering a container head).
step_again :: #force_inline proc "contextless" (w: ^$W) {
	when size_of(intrinsics.type_field_type(W, "steps")) > 0 {
		w.steps[0] += 1
	}
}

// Grows the level stack of a binary walk (`cbor`/`msgpack`) when nesting exceeds stack room.
deepen :: #force_inline proc "contextless" (w: ^$W, hs: ^hook.Regs, at: u64) -> u8 {
	r := hs^
	k := hook.deepen(w, &r, int(r.c), at)
	hs^ = r
	return k
}

// Whether more bytes follow the current window of a piece-streamed record reader.
window_more :: #force_inline proc "contextless" (r: ^tape.Records) -> bool {
	return r.opts.pieces != nil && !r.opts.pieces.last
}

// Common validation and initialization for binary `records_open` (CBOR / MessagePack).
records_init :: proc(
	r: ^tape.Records,
	frame: ^build.Frame($L),
	src: []u8,
	framing: tape.Framing,
	spec, max_spec: u8,
	f: ^tape.Format,
	opts: tape.Options,
	path: []tape.Step,
	release: proc(r: ^tape.Records),
) {
	if !build.records_init_common(r, src, framing, spec, max_spec, f, opts, path, {.Concatenated, .Elements, .Members}, build.ALL_FRAMINGS, release) {
		return
	}
	if e := build.frame_init(frame, path); e != nil {
		r.err, r.at = e, .Done
	}
}

// Common `item_refused` verdict for binary record framing (checks window-more truncation and passed container claims).
@(cold)
item_refused :: proc "contextless" (
	r: ^tape.Records,
	frame: ^build.Frame($L),
	res: hook.Walk_Result,
	rules: ^tape.Rules,
	codes: Detail_Codes,
) -> build.Frame_Step {
	more := window_more(r)
	if more && u8(res) == u8(tape.Fault_Kind.Truncated) {
		return .Wait
	}
	res := res
	for k in 0 ..< frame.depth {
		if lv := build.frame_level(frame, k); lv.need > u64(len(r.src)) {
			if more {
				return .Wait
			}
			res = hook.walk_result(lv.head, u8(tape.Fault_Kind.Truncated), codes.count_too_large)
			break
		}
	}
	_, r.err, _ = hook.walk_error(res, rules)
	r.at = .Done
	return .Fault
}

// Common record framing for binary streams: fast-paths `.Concatenated`, otherwise drives `build.frame_path`.
record_frame :: #force_inline proc(
	r: ^$R,
	format: ^tape.Format,
	allocator: runtime.Allocator,
	$get_rules: proc "contextless" () -> ^tape.Rules,
	$get_codes: proc "contextless" () -> Detail_Codes,
	$open: proc(r: ^R, outer, lv: ^$L, object: bool, depth: u64) -> build.Frame_Step,
	$child: proc(r: ^R, lv: ^L, object: bool) -> (u64, build.Frame_Step),
	$walk_item_fn: proc(src: []u8, lo: u64, lax: bool, opts: tape.Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64),
) -> (lo, cut: u64, ok: bool) {
	if r.framing == .Concatenated && r.at != .Done {
		n := u64(len(r.src))
		if r.pos >= n {
			if !window_more(&r.records) {
				r.at = .Done
			}
			return
		}
		return r.pos, n, true
	}
	pass :: proc(r: ^R, outer: ^L, depth: u64, allocator: runtime.Allocator) -> build.Frame_Step {
		codes := get_codes()
		if depth == 0 && len(r.src) == 0 {
			return item_refused(&r.records, &r.frame, hook.walk_result(0, u8(tape.Fault_Kind.Truncated), codes.no_item), get_rules(), codes)
		}
		tagged: u64
		when intrinsics.type_has_field(L, "tagged") {
			tagged = outer.tagged
		}
		none: hook.No_Hooks
		regs: hook.Regs
		ctx := context
		used_depth := depth + tagged
		read_depth := tape.read_depth(r.opts)
		limit := read_depth - used_depth if read_depth > used_depth else 0
		res, _, left := walk_item_fn(r.src, r.pos, tape.read_lax(r.opts), r.opts, limit, r.steps, &none, &regs, allocator, &ctx)
		if u8(res) != 0 {
			return item_refused(&r.records, &r.frame, res, get_rules(), codes)
		}
		r.steps, r.pos = left, u64(res) >> 16
		return .Done
	}
	tail :: proc(r: ^R) -> build.Frame_Step {
		if r.pos < u64(len(r.src)) {
			codes := get_codes()
			return item_refused(&r.records, &r.frame, hook.walk_result(r.pos, u8(tape.Fault_Kind.Bad_Char), codes.trailing), get_rules(), codes)
		}
		return .Wait if window_more(&r.records) else .Done
	}
	lo, ok = build.frame_path(r, &r.frame, format, get_rules(), allocator, open, child, pass, tail)
	return lo, u64(len(r.src)), ok
}

// Common `record_walk` for binary record streams: walks one record, re-walks hooklessly if the hook stopped early,
// updates record state, and invokes `take_fn` to advance the enclosing container level.
record_walk :: proc(
	r: ^$R,
	lo: u64,
	tagged: u64,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	rules: ^tape.Rules,
	codes: Detail_Codes,
	$walk_h: proc "contextless" (src: []u8, lo: u64, opts: tape.Options, limit, steps: u64, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64),
	$walk_none: proc "contextless" (src: []u8, lo: u64, opts: tape.Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64),
	$take_fn: proc(r: ^R),
) -> (walked: build.Record_Walk) {
	concatenated := r.framing == .Concatenated
	limit := tape.read_depth(r.opts)
	if !concatenated {
		used := 1 + u64(len(r.path)) + tagged
		limit = limit - used if limit > used else 0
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
		_ = item_refused(&r.records, &r.frame, end, rules, codes)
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

// Returns the exact source slice of a whole root item (`doc.src[start:doc.root_close]`) for zero-copy
// same-format emission, accounting for scalar prefix bytes via `bounds_fn` and root `.Tag_Number` facts.
verbatim_root :: #force_inline proc "contextless" (
	doc: ^tape.Document,
	allowed_flags: tape.Doc_Flags,
	needs_root_tag: bool,
	$bounds_fn: proc "contextless" (src: []u8, root: tape.Token) -> (head, tail: u8),
) -> (span: []u8, ok: bool) {
	if doc.partial != nil || len(doc.nodes) == 0 || (doc.ext != nil && doc.ext.format != nil) {
		return nil, false
	}
	if doc.flags - allowed_flags != {} || doc.root_close == 0 || doc.root_close > u64(len(doc.src)) || doc.nodes[0].role != .Value {
		return nil, false
	}
	root := doc.nodes[0]
	head, _ := bounds_fn(doc.src, root)
	if root.lo < u64(head) {
		return nil, false
	}
	start := root.lo - u64(head)
	if .Tag_Number in doc.present && (start > 0 || needs_root_tag) {
		has_root_tag := false
		for f in tape.facts_of(doc, tape.ROOT) {
			if f.kind == .Tag_Number {
				if f.lo < start {
					start = f.lo
				}
				has_root_tag = true
			}
		}
		if needs_root_tag && !has_root_tag {
			return nil, false
		}
	} else if needs_root_tag {
		return nil, false
	}
	if start >= doc.root_close {
		return nil, false
	}
	return doc.src[start:doc.root_close], true
}

// Estimates a bounded window end offset `win_end` (`pos < win_end <= n`) for `cap` records of average byte size `avg`,
// returning `ok = false` only when `min_window > 0` and the estimated span is below `min_window`.
concat_window_end :: #force_inline proc "contextless" (pos, n, index, avg: u64, cap: int, min_window: u64 = 0) -> (win_end: u64, ok: bool) {
	rem := n - pos
	if avg == 0 || u64(cap) > rem / avg { return n, min_window == 0 || rem >= min_window }
	est := u64(cap) * avg
	if min_window > 0 && est < min_window { return 0, false }
	pad := est / 8 if index >= 64 else est / 3
	target := rem if est >= rem - pad else est + pad
	return n if target >= rem - rem / 4 else pos + target, true
}

@(private = "file")
concat_prepare_local :: #force_inline proc "contextless" (lr: ^$R, src: []u8, opts: tape.Options, max_bytes: u64, chunk: ^tape.Record_Chunk, spec: $Spec, scratch: runtime.Allocator) {
	lr^ = {}
	lr.records = {src = src[:chunk.hi], opts = opts, framing = .Concatenated, pos = chunk.lo, at = .Open, max_bytes = max_bytes}
	lr.opts.runner, lr.opts.scratch = nil, scratch
	lr.spec, lr.steps = spec, tape.read_steps(lr.opts)
}

// Shared parallel `.Concatenated` record find driver for binary formats (`cbor`, `msgpack`).
records_find_concat_parallel :: proc(
	r: ^$R, format: ^tape.Format, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, cap: int,
	$S: $Spec, read: tape.Read_Options, caller: runtime.Allocator, plan_window: build.Plan_Window,
	$find_one: proc(lr: ^R, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read: tape.Read_Options, alloc: runtime.Allocator) -> int,
) -> (int, bool) {
	Find_Data :: struct { src: []u8, opts: tape.Options, max_bytes: u64, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read: tape.Read_Options }
	run_worker :: proc(data: rawptr, fw: ^build.Find_Worker) {
		d := (^Find_Data)(data)
		lr: R = ---
		for {
			k, ok := build.find_worker_next(fw)
			if !ok { return }
			chunk := &fw.chunks[k]
			if chunk.astray || chunk.limit == 0 { chunk.end_pos = chunk.lo; continue }
			concat_prepare_local(&lr, d.src, d.opts, d.max_bytes, chunk, S, fw.scratch)
			chunk.done = find_one(&lr, d.path, d.out[chunk.offset:][:chunk.limit], d.answers[chunk.offset:][:chunk.limit], d.read, fw.alloc)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
	}
	fd := Find_Data{r.src, r.opts, r.max_bytes, path, out, answers, read}
	return build.records_find_chunks(r, format, path, 0, cap, caller, &fd, nil, nil, run_worker, plan_window)
}

// Shared parallel `.Concatenated` record scan driver for binary formats (`cbor`, `msgpack`).
records_scan_concat_parallel :: proc(
	r: ^$R, format: ^tape.Format, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, cap: int,
	$S: $Spec, read: tape.Read_Options, caller: runtime.Allocator, plan_window: build.Plan_Window, whole_fast: bool,
	$scan_one: proc(lr: ^R, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read: tape.Read_Options, backing, batch_alloc: runtime.Allocator, lent: ^[]tape.Node) -> int,
	whole_fn: proc(src: []u8, opts: tape.Options, max_bytes: u64, block: ^tape.Record_Block, blk_alloc, batch_alloc, scratch: runtime.Allocator, chunks: []tape.Record_Chunk, cursor: ^uint, out: []tape.Record, docs: []tape.Document) = nil,
) -> (int, bool) {
	Whole_Fn :: proc(src: []u8, opts: tape.Options, max_bytes: u64, block: ^tape.Record_Block, blk_alloc, batch_alloc, scratch: runtime.Allocator, chunks: []tape.Record_Chunk, cursor: ^uint, out: []tape.Record, docs: []tape.Document)
	Scan_Data :: struct { src: []u8, opts: tape.Options, max_bytes: u64, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read: tape.Read_Options, whole_fast: bool, whole_fn: Whole_Fn }
	run_worker :: proc(data: rawptr, sw: ^build.Scan_Worker, wid: int) {
		d := (^Scan_Data)(data)
		block := &sw.blocks[wid].block
		if d.whole_fast && d.whole_fn != nil {
			opts := d.opts
			opts.runner, opts.scratch = nil, sw.scratch
			scratch := sw.scratch if sw.scratch.procedure != nil else block.backing
			d.whole_fn(d.src, opts, d.max_bytes, block, tape.record_block_allocator(block), sw.batch_alloc, scratch, sw.chunks, &sw.claim.cursor, d.out, d.docs)
			return
		}
		lr: R = ---
		inited := false
		lent: []tape.Node
		for {
			k, ok := build.scan_worker_next(sw)
			if !ok { break }
			chunk := &sw.chunks[k]
			if chunk.astray || chunk.limit == 0 { chunk.end_pos = chunk.lo; continue }
			saved_block := lr.block if inited else block^
			concat_prepare_local(&lr, d.src, d.opts, d.max_bytes, chunk, S, sw.scratch)
			lr.block = saved_block
			inited = true
			chunk.done = scan_one(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], d.read, block.backing, sw.batch_alloc, &lent)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
		if inited { block^ = lr.block }
	}
	sd := Scan_Data{r.src, r.opts, r.max_bytes, demand, out, docs, read, whole_fast, whole_fn}
	return build.records_scan_chunks(r, format, demand, docs, 0, cap, caller, &sd, nil, nil, run_worker, plan_window, whole_fast)
}
