package query

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/base/peg"
import "stury:lib/base/spell"
import "stury:lib/base/stack"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Layer-4 bridge between Layer-0 `lib/base/peg` and `tape.Document` / `query.Value`.
//
// `peg_events_to_value` materializes a PEG VM event stream into an owned `tape.Document`
// whose `doc.src` stores `[matched_input[start..<end]]` or `[matched_input[start..<end] | 0 | key_and_const_pool]`
// (with `doc.root_close = u64(end - start)`). Matched scalars and containers point directly into
// `[0..root_close]` so `query.value_place` reports exact source positions (including propagated
// `tape.Origin`), while synthesized keys and constant fields live past `doc.root_close` so
// `query.value_place` returns absent on constants.

@(rodata)
PEG_FORMAT := tape.Format {
	name      = "peg",
	id        = 0,
	options   = .None,
	facts     = {},
	caps      = {},
	dups      = .Last,
	number    = peg_number,
	same_text = tape.plain_same_text,
	key_hash  = tape.plain_key_hash,
	close_end = peg_close_end,
	raw_span  = peg_raw_span,
}

@(private = "file")
peg_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo { return {kind = .Wide} }
	lo, hi := t.lo, t.lo + u64(t.n)
	if lo < hi && src[lo] == '+' {
		lo += 1
		if lo >= hi || src[lo] == '+' || src[lo] == '-' { return {kind = .Wide} }
	}
	num, ok := spell.number_strict(src, lo, hi)
	return num if ok else {kind = .Wide}
}

@(private = "file")
peg_close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (end: u64, ok: bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) { return 0, false }
	limit := min(doc.root_close, u64(len(doc.src)))
	if at == tape.ROOT { return limit, true }
	t := doc.nodes[at]
	if t.kind < .Array { return 0, false }
	end = min(t.lo, limit)
	stop := int(min(u64(at) + u64(t.n), u64(len(doc.nodes))))
	for i := int(at) + 1; i < stop; i += 1 {
		c := doc.nodes[i]
		if c.role == .Key || c.lo > limit { continue }
		ce := min(c.lo + u64(c.n), limit) if c.kind < .Array else c.lo
		if ce > end { end = ce }
	}
	return end, true
}

@(private = "file")
peg_raw_span :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (lo, hi: u64, ok: bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) || at != tape.ROOT { return 0, 0, false }
	return 0, min(doc.root_close, u64(len(doc.src))), true
}

// Builds `peg.Limits` from heap depth/memory caps, step budget, cancellation flag, and optional node/step caps.
@(private, require_results)
peg_limits :: proc "contextless" (h: ^Heap, budget: ^Step_Budget, max_nodes: u32 = 0, max_steps: u64 = 0) -> peg.Limits {
	lim := peg.Limits{max_depth = depth_limit(h) if h != nil else tape.DEFAULT_DEPTH}
	if max_nodes > 0 {
		// Containers emit 2 events (Open + Close), scalars/keys/consts emit 1; exact node cap is checked on build.
		lim.max_events = int(min(u64(max_nodes) * 2, u64(max(int))))
	}
	if budget != nil {
		lim.cancel = budget.cancel
		if rem, limited := step_budget_remaining(budget); limited {
			lim.max_steps = max(rem, u64(1))
		}
	}
	if max_steps > 0 {
		lim.max_steps = min(lim.max_steps, max_steps) if lim.max_steps > 0 else max_steps
	}
	if h != nil && h.limit > 0 {
		rem_heap := h.limit - h.used if h.used < h.limit else u64(0)
		cap_bytes := min(u64(peg.DEFAULT_MEMO_BYTES), rem_heap / 4)
		lim.max_memo_bytes = int(cap_bytes) if cap_bytes > 0 else -1
	}
	return lim
}

@(private = "file")
peg_place_msg :: proc(buf: []u8, label, input: string, prog: ^peg.Program, res: peg.Run_Result, with_steps: bool) -> string {
	line, col := peg.offset_to_line_col(input, res.furthest_pos)
	rule_name := prog.rules[res.furthest_rule].name if int(res.furthest_rule) < len(prog.rules) else ""
	head: string
	if len(rule_name) > 0 {
		if with_steps {
			head = fmt.bprintf(buf, "%s at line %d, col %d (rule '%s', %d steps)", label, line, col, rule_name, res.steps_used)
		} else {
			head = fmt.bprintf(buf, "%s at line %d, col %d (rule '%s')", label, line, col, rule_name)
		}
	} else if with_steps {
		head = fmt.bprintf(buf, "%s at line %d, col %d (%d steps)", label, line, col, res.steps_used)
	} else {
		head = fmt.bprintf(buf, "%s at line %d, col %d", label, line, col)
	}
	if !with_steps {
		exp_buf: [192]u8 = ---
		if exp := peg.format_expected(exp_buf[:], prog, res); len(exp) > 0 {
			rem := buf[len(head):]
			if len(rem) > 11 + len(exp) {
				n := copy(rem, ": expected ")
				n += copy(rem[n:], exp)
				return string(buf[:len(head) + n])
			}
		}
	}
	return head
}

@(private = "file", require_results)
peg_fail_budget :: proc(h: ^Heap, kind: tape.Budget_Kind, prog: ^peg.Program = nil, input := "", res: peg.Run_Result = {}) -> Status {
	if prog != nil && res.steps_used > 0 {
		label := "PEG step limit exceeded" if kind == .Steps else "PEG node limit exceeded"
		buf: [384]u8 = ---
		msg := peg_place_msg(buf[:], label, input, prog, res, with_steps = true)
		if tv, tst := text_value(h, msg); tst == .Ok {
			_ = fail(h, .Budget, .Match, a = tv, detail = text_of(tv))
			release(h, tv)
			h.err.budget = kind
			return .Error
		}
	}
	_ = fail(h, .Budget, .Match)
	h.err.budget = kind
	return .Error
}

@(private = "file", require_results)
peg_run :: proc(
	h: ^Heap, prog: ^peg.Program, scratch: ^peg.Scratch,
	input: string, start: int, rule_id: u16, emit, partial: bool,
	budget: ^Step_Budget, max_nodes: u32, keep_memo := false, max_steps: u64 = 0,
) -> (res: peg.Run_Result, status: Status) {
	if h == nil { return {status = .Memory}, .Error }
	if scratch == nil || (!scratch.initialized && !peg.scratch_init(scratch, heap_allocator(h))) {
		return {status = .Memory}, fail_memory(h)
	}
	if budget != nil {
		if budget.cancel != nil && intrinsics.atomic_load_explicit(budget.cancel, .Relaxed) != 0 {
			return {status = .Cancelled}, peg_fail_budget(h, .Steps)
		}
		if rem, limited := step_budget_remaining(budget); limited && rem == 0 {
			return {status = .Steps_Limit}, peg_fail_budget(h, .Steps)
		}
	}
	lim := peg_limits(h, budget, max_nodes, max_steps)
	res = peg.match_at(prog, scratch, input, start, rule_id, emit, lim, keep_memo = keep_memo) if partial else peg.match_full(prog, scratch, input, rule_id, emit, lim)
	if budget != nil && res.steps_used > 0 { step_budget_spend(budget, res.steps_used) }
	switch res.status {
	case .Ok, .No_Match, .Invalid_Rule: status = .Ok
	case .Steps_Limit, .Cancelled:       status = peg_fail_budget(h, .Steps, prog, input, res)
	case .Events_Limit:                  status = peg_fail_budget(h, .Nodes, prog, input, res)
	case .Depth_Limit:                   status = fail(h, .Depth, .Match)
	case .Memory:                        status = fail_memory(h)
	}
	if (!emit || res.status != .Ok) && !keep_memo { peg.scratch_trim(scratch) }
	return res, status
}

// Runs `peg.match_at` with query budgets, deducting spent steps and mapping fatal VM statuses into `Heap.err`.
// Trims `scratch` unless `emit && res.status == .Ok` or `keep_memo` (caller consumes `scratch.events` then calls `peg.scratch_trim`).
@(require_results)
peg_match_at :: proc(
	h: ^Heap, prog: ^peg.Program, scratch: ^peg.Scratch,
	input: string, start: int, rule_id: u16, emit: bool,
	budget: ^Step_Budget = nil, max_nodes: u32 = 0, keep_memo := false, max_steps: u64 = 0,
) -> (res: peg.Run_Result, status: Status) {
	return peg_run(h, prog, scratch, input, start, rule_id, emit, true, budget, max_nodes, keep_memo = keep_memo, max_steps = max_steps)
}

// Runs `peg.match_full` with query budgets, deducting spent steps and mapping fatal VM statuses into `Heap.err`.
// Trims `scratch` unless `emit && res.status == .Ok` (caller consumes `scratch.events` then calls `peg.scratch_trim`).
@(require_results)
peg_match_full :: proc(
	h: ^Heap, prog: ^peg.Program, scratch: ^peg.Scratch,
	input: string, rule_id: u16, emit: bool,
	budget: ^Step_Budget = nil, max_nodes: u32 = 0,
) -> (res: peg.Run_Result, status: Status) {
	return peg_run(h, prog, scratch, input, 0, rule_id, emit, false, budget, max_nodes)
}

@(private = "file")
origin_from_1based :: proc "contextless" (byte, line, col: u64) -> tape.Origin {
	return {byte = byte, line = line - 1 if line > 0 else 0, col = col - 1 if col > 0 else 0}
}

// Parses `input` with `prog` (full match when `!partial`, unanchored at `start` when `partial`) and materializes
// the matched event stream into an owned `PEG_FORMAT` `tape.Document` wrapped as a `query.Value`.
// On `.No_Match` or `.Invalid_Rule`, returns `(ABSENT, res, .Ok)`. Fatal budget/depth/memory faults return `.Error`.
@(require_results)
peg_parse_to_document :: proc(
	h: ^Heap, prog: ^peg.Program, scratch: ^peg.Scratch,
	input: string, rule_id: u16,
	partial: bool = false, start: int = 0,
	budget: ^Step_Budget = nil, max_nodes: u32 = 0,
	origin: Maybe(tape.Origin) = nil,
	synthetic: bool = false,
	origin_spans: []tape.Origin_Span = nil,
) -> (val: Value, res: peg.Run_Result, status: Status) {
	span_start := start if partial else 0
	res, status = peg_run(h, prog, scratch, input, span_start, rule_id, true, partial, budget, max_nodes)
	if status != .Ok || res.status != .Ok { return ABSENT, res, status }
	defer peg.scratch_trim(scratch)
	eff_origin := origin
	lo_in := clamp(span_start, 0, clamp(res.end_pos, 0, len(input)))
	if lo_in > 0 && !synthetic && len(origin_spans) == 0 {
		base := origin.? or_else tape.Origin{}
		pl := tape.offset_place(transmute([]u8)input[:lo_in], nil, u64(lo_in), base.byte, base.line + 1)
		if pl.ok {
			if pl.line == base.line + 1 { pl.col += base.col }
			eff_origin = origin_from_1based(pl.byte, pl.line, pl.col)
		}
	}
	val, status = peg_events_to_value(h, prog, scratch.events[:], input, span_start, res.end_pos, max_nodes, eff_origin, synthetic, origin_spans)
	return val, res, status
}

@(private = "file")
Pool_Span :: struct {
	lo: u64, // 0 = uncached; valid pool offsets are always >= n_in + 1 >= 1
	n:  u32,
}

@(private = "file")
Emit_Frame :: struct {
	at:          tape.Node_Index,
	children:    u32,
	pending_key: i32,
	is_obj:      bool,
}

@(private = "file")
Peg_Emit :: struct {
	h:            ^Heap,
	prog:         ^peg.Program,
	nodes:        [dynamic]tape.Node,
	src_buf:      [dynamic]u8,
	counts:       [dynamic]tape.Child_Count,
	open_stack:   stack.Small_Stack(Emit_Frame, 32),
	key_stack:    [64]Pool_Span,
	const_stack:  [64]Pool_Span,
	key_cache:    []Pool_Span,
	const_cache:  []Pool_Span,
	max_nodes:    u32,
	pool_started: bool,
}

@(private = "file")
peg_has_multi_root :: proc "contextless" (events: []peg.Event) -> bool {
	depth, top_values := 0, 0
	for ev in events {
		switch ev.kind {
		case .Open_Obj, .Open_Arr:
			if depth == 0 {
				top_values += 1
				if top_values > 1 { return true }
			}
			depth += 1
		case .Close:
			if depth > 0 { depth -= 1 }
		case .Scalar, .Const:
			if depth == 0 {
				top_values += 1
				if top_values > 1 { return true }
			}
		case .Key:
		}
	}
	return false
}

@(private = "file", require_results)
peg_push_node :: proc(em: ^Peg_Emit, node: tape.Node) -> Status {
	next := u64(len(em.nodes)) + 1
	if em.max_nodes > 0 && next > u64(em.max_nodes) { return peg_fail_budget(em.h, .Nodes) }
	if next >= u64(tape.NO_NODE) { return fail_memory(em.h) }
	if _, err := append(&em.nodes, node); err != nil { return fail_memory(em.h) }
	return .Ok
}

@(private = "file", require_results)
peg_pool_append :: proc(em: ^Peg_Emit, text: string) -> (span: Pool_Span, status: Status) {
	if u64(len(text)) > u64(max(u32)) { return {}, fail(em.h, .Range, .Match) }
	if !em.pool_started {
		// 1-byte separator so every pool offset is strictly > doc.root_close (and >= 1 when n_in == 0).
		if _, err := append(&em.src_buf, 0); err != nil { return {}, fail_memory(em.h) }
		em.pool_started = true
	}
	lo := u64(len(em.src_buf))
	if len(text) > 0 {
		if _, err := append(&em.src_buf, ..transmute([]u8)text); err != nil { return {}, fail_memory(em.h) }
	}
	return {lo = lo, n = u32(len(text))}, .Ok
}

@(private = "file", require_results)
peg_ensure_cache :: proc(h: ^Heap, n: int, cache: ^[]Pool_Span, stack_buf: []Pool_Span) -> Status {
	if len(cache^) > 0 || n <= 0 { return .Ok }
	if n <= len(stack_buf) {
		cache^ = stack_buf[:n]
		return .Ok
	}
	c, err := make([]Pool_Span, n, heap_allocator(h))
	if err != nil { return fail_memory(h) }
	cache^ = c
	return .Ok
}

@(private = "file", require_results)
peg_attach_parent :: proc(em: ^Peg_Emit) -> (attached: bool, status: Status) {
	if stack.len(&em.open_stack) == 0 { return true, .Ok }
	top := stack.top(&em.open_stack)
	if top.is_obj {
		if top.pending_key < 0 { return false, .Ok }
		kid := u32(top.pending_key)
		top.pending_key = -1
		peg_ensure_cache(em.h, len(em.prog.keys), &em.key_cache, em.key_stack[:]) or_return
		kspan := em.key_cache[kid]
		if kspan.lo == 0 {
			kspan = peg_pool_append(em, em.prog.keys[kid]) or_return
			em.key_cache[kid] = kspan
		}
		peg_push_node(em, {lo = kspan.lo, n = kspan.n, kind = .String, role = .Key}) or_return
	}
	top.children += 1
	return true, .Ok
}

@(private = "file", require_results)
peg_close_top :: proc(em: ^Peg_Emit) -> Status {
	closed := stack.top(&em.open_stack)^
	stack.pop(&em.open_stack)
	if docbuf.close_container(em.nodes[:], &em.counts, closed.at, closed.children, preserve_flags = false) != nil {
		return fail_memory(em.h)
	}
	return .Ok
}

@(private = "file", require_results)
peg_const_node :: proc(em: ^Peg_Emit, const_id: u32) -> (node: tape.Node, status: Status) {
	peg_ensure_cache(em.h, len(em.prog.consts), &em.const_cache, em.const_stack[:]) or_return
	c := em.prog.consts[const_id]
	span := em.const_cache[const_id]
	kind: tape.Kind
	text: string
	buf: [48]u8

	switch v in c {
	case nil:    kind, text = .Null, "null"
	case bool:   kind, text = .True if v else .False, "true" if v else "false"
	case string: kind, text = .String, v
	case i64:
		kind = .Number
		if span.lo == 0 { text = strconv.write_int(buf[:], v, 10) }
	case u64:
		kind = .Number
		if span.lo == 0 { text = strconv.write_uint(buf[:], v, 10) }
	case f64:
		if math.is_nan(v) || math.is_inf(v) {
			kind, text = .Null, "null"
		} else {
			kind = .Number
			if span.lo == 0 {
				text, _ = spell.format_f64_layout(v, buf[:], {
					min_plain_point = -4, max_plain_point = 17,
					min_exp_digits = 1, trailing_dot_zero = true, keep_neg_zero = true,
				})
			}
		}
	}

	if span.lo == 0 {
		span = peg_pool_append(em, text) or_return
		em.const_cache[const_id] = span
	}
	sp: u16
	if kind == .Number {
		sp, _ = tape.scan_json_number(em.src_buf[span.lo:][:span.n], true)
	}
	return tape.Node{lo = span.lo, n = span.n, kind = kind, role = .Value, spelling = sp}, .Ok
}

// Materializes a matched PEG event stream into an owned `PEG_FORMAT` `tape.Document` wrapped as a `query.Value`.
@(require_results)
peg_events_to_value :: proc(
	h: ^Heap, prog: ^peg.Program, events: []peg.Event,
	input: string, start, end_pos: int,
	max_nodes: u32 = 0, origin: Maybe(tape.Origin) = nil,
	synthetic: bool = false,
	origin_spans: []tape.Origin_Span = nil,
) -> (val: Value, status: Status) {
	alloc := heap_allocator(h)
	n_in := clamp(end_pos, 0, len(input))
	lo_in := clamp(start, 0, n_in)
	span_n := n_in - lo_in
	if u64(span_n) > u64(max(u32)) { return ABSENT, fail(h, .Range, .Match) }

	rebase :: #force_inline proc "contextless" (pos: u32, lo_in, n_in: int) -> u32 {
		return u32(clamp(int(pos), lo_in, n_in) - lo_in)
	}

	em := Peg_Emit{h = h, prog = prog, max_nodes = max_nodes}
	em.nodes.allocator = alloc
	em.src_buf.allocator = alloc
	em.counts.allocator = alloc
	defer {
		delete(em.nodes)
		delete(em.src_buf)
		delete(em.counts)
		delete(em.open_stack.dyn)
		if len(em.key_cache) > 0 && raw_data(em.key_cache) != raw_data(em.key_stack[:]) { delete(em.key_cache, alloc) }
		if len(em.const_cache) > 0 && raw_data(em.const_cache) != raw_data(em.const_stack[:]) { delete(em.const_cache, alloc) }
	}

	if span_n > 0 {
		if resize(&em.src_buf, span_n) != nil { return ABSENT, fail_memory(h) }
		copy(em.src_buf[:span_n], input[lo_in:n_in])
	}

	limit_depth := depth_limit(h)
	if len(events) > 0 && peg_has_multi_root(events) {
		if 1 > limit_depth { return ABSENT, fail(h, .Depth, .Match) }
		peg_push_node(&em, {lo = u64(rebase(events[0].lo, lo_in, n_in)), kind = .Array, role = .Value}) or_return
		small_stack_push(h, &em.open_stack, Emit_Frame{at = 0, pending_key = -1}) or_return
	}

	skip_depth := 0
	for ev in events {
		if skip_depth > 0 {
			#partial switch ev.kind {
			case .Open_Obj, .Open_Arr: skip_depth += 1
			case .Close:               skip_depth -= 1
			}
			continue
		}
		switch ev.kind {
		case .Key:
			if stack.len(&em.open_stack) > 0 {
				top := stack.top(&em.open_stack)
				if top.is_obj { top.pending_key = i32(ev.payload) }
			}
		case .Open_Obj, .Open_Arr:
			if !(peg_attach_parent(&em) or_return) { skip_depth = 1; continue }
			if stack.len(&em.open_stack) + 1 > limit_depth { return ABSENT, fail(h, .Depth, .Match) }
			at := tape.Node_Index(len(em.nodes))
			peg_push_node(&em, {lo = u64(rebase(ev.lo, lo_in, n_in)), kind = .Object if ev.kind == .Open_Obj else .Array, role = .Value}) or_return
			small_stack_push(h, &em.open_stack, Emit_Frame{at = at, pending_key = -1, is_obj = (ev.kind == .Open_Obj)}) or_return
		case .Close:
			if stack.len(&em.open_stack) > 0 { peg_close_top(&em) or_return }
		case .Scalar, .Const:
			if !(peg_attach_parent(&em) or_return) { continue }
			node: tape.Node
			if ev.kind == .Scalar {
				ev_lo := clamp(int(ev.lo), lo_in, n_in)
				ev_hi := clamp(int(ev.hi), ev_lo, n_in)
				kind: tape.Kind
				sp: u16
				switch ev.coerce {
				case .None, .Str:   kind = .String
				case .Int, .Float:
					kind = .Number
					num_lo := ev_lo + 1 if ev_lo + 1 < ev_hi && input[ev_lo] == '+' && input[ev_lo + 1] != '-' && input[ev_lo + 1] != '+' else ev_lo
					sp, _ = tape.scan_json_number(transmute([]u8)input[num_lo:ev_hi], true)
				case .Null:         kind = .Null
				case .Bool:
					bval, _ := peg.coerce_bool(input[ev_lo:ev_hi])
					kind = .True if bval else .False
				}
				if u64(ev_hi - ev_lo) > u64(max(u32)) { return ABSENT, fail(h, .Range, .Match) }
				node = {lo = u64(ev_lo - lo_in), n = u32(ev_hi - ev_lo), kind = kind, role = .Value, spelling = sp}
			} else {
				node = peg_const_node(&em, ev.payload) or_return
			}
			peg_push_node(&em, node) or_return
		}
	}

	if len(em.nodes) == 0 {
		peg_push_node(&em, {lo = 0, n = u32(span_n), kind = .String, role = .Value}) or_return
	}
	for stack.len(&em.open_stack) > 0 { peg_close_top(&em) or_return }
	docbuf.sort_counts(em.counts[:])

	ext: ^tape.Doc_Ext
	if !synthetic && len(origin_spans) > 0 {
		use_spans := origin_spans
		rebased: []tape.Origin_Span
		if lo_in > 0 || n_in < len(input) {
			rerr: runtime.Allocator_Error
			rebased, rerr = tape.rebase_origin_spans(origin_spans, transmute([]u8)input, u64(lo_in), u64(n_in), alloc)
			if rerr != nil { return ABSENT, fail_memory(h) }
			use_spans = rebased
		}
		defer if rebased != nil { delete(rebased, alloc) }
		orig := origin.? or_else tape.Origin{}
		if (origin == nil || lo_in > 0) && len(use_spans) > 0 {
			orig = origin_from_1based(use_spans[0].byte, u64(use_spans[0].line), u64(use_spans[0].col))
		}
		eerr: runtime.Allocator_Error
		ext, eerr = tape.ext_make({origin = orig, origin_spans = use_spans}, alloc)
		if eerr != nil { return ABSENT, fail_memory(h) }
	} else if orig, has_orig := origin.?; has_orig {
		eerr: runtime.Allocator_Error
		ext, eerr = tape.ext_make({origin = orig}, alloc)
		if eerr != nil { return ABSENT, fail_memory(h) }
	}

	doc := tape.Document{
		src        = docbuf.take_slice(&em.src_buf),
		nodes      = docbuf.take_slice(&em.nodes),
		counts     = docbuf.take_slice(&em.counts),
		format     = &PEG_FORMAT,
		ext        = ext,
		root_close = u64(span_n),
		flags      = {.Owns_Src},
		allocator  = alloc,
	}
	val, status = document_value(h, doc, owned = true, synthetic = synthetic)
	if status != .Ok {
		tape.destroy_document(&doc)
		return ABSENT, status
	}
	return val, .Ok
}

// `Embed_Provider` adapter for `~peg(...)` / `~peg{...}` / `~peg#{...}#` across jq and SQL.
peg_embed_provider :: proc "contextless" () -> Embed_Provider {
	return {
		compile      = peg_embed_compile,
		destroy      = peg_embed_destroy,
		compose_plan = peg_embed_compose_plan,
		run          = peg_embed_run,
	}
}

@(private = "file")
peg_embed_compile :: proc(req: Embed_Compile_Request) -> (res: Embed_Compile_Result, err: Compile_Error) {
	prog, perr, ok := peg.compile(req.src, req.allocator)
	if !ok {
		defer peg.error_destroy(&perr, req.allocator)
		kind: Compile_Error_Kind = .Memory if perr.message == "out of memory" else .Syntax
		return {}, compile_error(kind, perr.offset, perr.message, req.allocator)
	}
	return {handle = prog}, {}
}

@(private = "file")
peg_embed_destroy :: proc(handle: rawptr, _: runtime.Allocator) {
	if handle != nil {
		peg.destroy_program((^peg.Program)(handle))
	}
}

@(private = "file")
peg_embed_compose_plan :: proc(_: rawptr, _: Source_Demand, _: []string, allocator: runtime.Allocator) -> (Plan, bool) {
	return Plan{
		main      = whole_demand(facts = false, reason = .Whole_Op),
		allocator = allocator,
	}, true
}

@(private = "file")
peg_embed_set_err :: proc(req: Embed_Run_Request, h: ^Heap, msg: string, fallback: string) {
	if req.err_msg == nil { return }
	if req.err_msg_owned != nil {
		if cl, cerr := strings.clone(msg, heap_allocator(h)); cerr == nil {
			req.err_msg^ = cl
			req.err_msg_owned^ = true
			return
		}
		req.err_msg_owned^ = false
	}
	req.err_msg^ = fallback
}

@(private = "file")
peg_embed_origin :: proc(
	v: Value,
	text: string,
	keep_origins: bool,
	alloc: runtime.Allocator,
) -> (origin: Maybe(tape.Origin), spans: []tape.Origin_Span, synthetic: bool, oom: bool) {
	if !keep_origins {
		return nil, nil, true, false
	}
	d, at, from_doc := value_doc_origin(v)
	if !from_doc || d == nil || uint(at) >= uint(len(d.doc.nodes)) {
		return nil, nil, true, false
	}
	if d.doc.format != nil && .Binary in d.doc.format.caps {
		return nil, nil, true, false
	}
	t := d.doc.nodes[at]
	if d.doc.format == &PEG_FORMAT && t.lo > d.doc.root_close {
		return nil, nil, true, false
	}
	if t.spelling & tape.SPELLING_PLACED != 0 || tape.text_decodes(t) {
		return nil, nil, true, false
	}
	if t.lo > u64(len(d.doc.src)) || u64(t.n) > u64(len(d.doc.src)) - t.lo {
		return nil, nil, true, false
	}
	if string(d.doc.src[t.lo : t.lo + u64(t.n)]) != text {
		return nil, nil, true, false
	}
	if d.doc.format == &PEG_FORMAT && d.doc.ext != nil && len(d.doc.ext.origin_spans) > 0 {
		rebased, rerr := tape.rebase_origin_spans(d.doc.ext.origin_spans, d.doc.src, t.lo, t.lo + u64(t.n), alloc)
		if rerr != nil {
			if rebased != nil { delete(rebased, alloc) }
			return nil, nil, true, true
		}
		if len(rebased) > 0 {
			return origin_from_1based(rebased[0].byte, u64(rebased[0].line), u64(rebased[0].col)), rebased, false, false
		}
		delete(rebased, alloc)
	}
	pl := tape.place_at(&d.doc, &d.index, t.lo)
	if !pl.ok || pl.line == 0 || pl.col == 0 {
		return nil, nil, true, false
	}
	return origin_from_1based(pl.byte, pl.line, pl.col), nil, false, false
}

@(private = "file")
peg_embed_run :: proc(req: Embed_Run_Request, emit: Emit_Proc, emit_data: rawptr) -> Run_End {
	prog := (^peg.Program)(req.handle)
	h := req.h
	if prog == nil || h == nil { return .Failed }

	budget, bok := embed_step_budget(req.steps_remaining)
	if !bok { return .Exceeded }
	sb := step_budget_init(budget.steps, req.cancel)
	defer embed_step_budget_finish(req.steps_remaining, &sb)

	if req.input.kind == .Absent || type_of(req.input) != .String {
		if req.err_msg != nil {
			req.err_msg^ = "~peg: requires string input"
			if req.err_msg_owned != nil { req.err_msg_owned^ = false }
		}
		return .Failed
	}

	alloc := heap_allocator(h)
	text, text_owned, derr := decoded_text_of(req.input, alloc)
	if derr != nil { return .Exceeded }
	defer if text_owned { delete(text, alloc) }

	origin, origin_spans, synthetic, oom := peg_embed_origin(req.input, text, req.keep_origins, alloc)
	if oom { return .Exceeded }
	defer if origin_spans != nil { delete(origin_spans, alloc) }

	sc: peg.Scratch
	defer peg.scratch_destroy(&sc)
	val, res, st := peg_parse_to_document(
		h, prog, &sc, text, prog.entry_rule,
		partial = false, start = 0,
		budget = &sb, origin = origin, synthetic = synthetic, origin_spans = origin_spans,
	)
	if st != .Ok {
		if h.tainted {
			clear_error(h)
			return .Tainted
		}
		if req.cancel != nil && intrinsics.atomic_load_explicit(req.cancel, .Relaxed) != 0 {
			clear_error(h)
			return .Stopped
		}
		if h.err.kind == .Budget || h.err.kind == .Memory {
			if req.err_msg != nil && h.err.kind == .Budget && len(h.err.detail) > 0 {
				buf: [256]u8 = ---
				msg := fmt.bprintf(buf[:], "~peg: %s", h.err.detail)
				peg_embed_set_err(req, h, msg, "~peg: budget exceeded")
			}
			clear_error(h)
			return .Exceeded
		}
		e := take_error(h)
		defer destroy_error(h, &e)
		buf: [256]u8 = ---
		msg := fmt.bprintf(buf[:], "~peg: %s", error_summary(&e, "PEG parse failed"))
		peg_embed_set_err(req, h, msg, "~peg: PEG parse failed")
		return .Failed
	}
	if res.status != .Ok {
		buf: [384]u8 = ---
		msg := peg_place_msg(buf[:], "~peg: PEG parse failed", text, prog, res, with_steps = false)
		peg_embed_set_err(req, h, msg, "~peg: PEG parse failed")
		return .Failed
	}
	if emit == nil {
		release(h, val)
		return .Done
	}
	_ = emit(emit_data, val)
	return .Done
}
