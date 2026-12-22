package peg

import "base:intrinsics"
import "core:unicode/utf8"
import "stury:lib/base/regex"

@(private = "file", require_results)
match_preflight :: proc(
	p: ^Program,
	s: ^Scratch,
	input: string,
	start: int,
	rule_id: u16,
	limits: Limits,
	keep_memo := false,
) -> (memo_enabled: bool, max_slab_events: int, err_res: Run_Result, ok: bool) {
	if p == nil || int(rule_id) >= len(p.rules) { return false, 0, Run_Result{status = .Invalid_Rule}, false }
	if s == nil || !s.initialized || len(input) > int(max(i32)) { return false, 0, Run_Result{status = .Memory}, false }
	if start < 0 || start > len(input) {
		return false, 0, Run_Result{status = .No_Match, furthest_pos = start, furthest_rule = rule_id}, false
	}
	if keep_memo {
		clear(&s.calls)
		clear(&s.choices)
		clear(&s.events)
		clear(&s.cap_stack)
	} else {
		scratch_reset(s)
	}
	memo_ok: bool
	memo_enabled, max_slab_events, memo_ok = prepare_memo(p, s, limits, keep_memo)
	if !memo_ok { return false, 0, Run_Result{status = .Memory}, false }
	return memo_enabled, max_slab_events, {}, true
}

@(private = "file", require_results)
vm_run :: proc(
	p: ^Program,
	s: ^Scratch,
	input: string,
	start: int,
	rule_id: u16,
	emit: bool,
	limits: Limits,
	steps: u64,
	memo_enabled: bool,
	max_slab_events: int,
) -> Run_Result {
	pc := int(p.rules[rule_id].entry_pc)
	if emit {
		sup := i32(1) if p.rules[rule_id].is_silent else i32(0)
		res := vm_exec(p, s, input, start, pc, rule_id, sup, limits, steps, memo_enabled, max_slab_events, true)
		if res.status != .Ok { clear(&s.events) }
		return res
	}
	return vm_exec(p, s, input, start, pc, rule_id, 0, limits, steps, memo_enabled, 0, false)
}

// Matches `rule_id` starting at byte offset `start` of `input` (unanchored at end).
// When `emit` is true, tree construction events are recorded in `s.events` on `.Ok`.
// When `emit` is false, all event opcodes are skipped (zero allocations on reused `Scratch`).
// `keep_memo = true` requires identical `(p, input)` as the preceding call (intervening `scratch_trim`
// or disabled-memo calls are safe and start cold).
@(require_results)
match_at :: proc(p: ^Program, s: ^Scratch, input: string, start: int, rule_id: u16, emit: bool, limits: Limits = {}, keep_memo := false) -> Run_Result {
	memo_enabled, max_slab_events, err_res, ok := match_preflight(p, s, input, start, rule_id, limits, keep_memo)
	if !ok { return err_res }
	return vm_run(p, s, input, start, rule_id, emit, limits, 0, memo_enabled, max_slab_events)
}

@(private = "file", require_results)
class_contains_byte :: proc "contextless" (cc: ^Char_Class, b: u8) -> bool {
	if b >= 0x80 { return false }
	return ((cc.ascii[b >> 6] & (u64(1) << (b & 63))) != 0) != cc.negated
}

@(private = "file", require_results)
ranges_subset :: proc "contextless" (sub, sup: []Rune_Range) -> bool {
	for r in sub {
		covered := false
		for sr in sup {
			if r.lo >= sr.lo && r.hi <= sr.hi { covered = true; break }
		}
		if !covered { return false }
	}
	return true
}

@(private = "file", require_results)
ranges_disjoint :: proc "contextless" (a, b: []Rune_Range) -> bool {
	for ra in a {
		for rb in b {
			if ra.lo <= rb.hi && rb.lo <= ra.hi { return false }
		}
	}
	return true
}

// Conservative check that every codepoint accepted by `sub` is also accepted by `sup`.
@(private = "file", require_results)
class_is_subset :: proc "contextless" (sub, sup: ^Char_Class) -> bool {
	if sub == sup { return true }
	if !sub.negated && !sup.negated {
		if (sub.ascii[0] & ~sup.ascii[0]) != 0 || (sub.ascii[1] & ~sup.ascii[1]) != 0 { return false }
		return len(sub.ranges) == 0 || ranges_subset(sub.ranges, sup.ranges)
	}
	if sub.negated && sup.negated {
		if (sup.ascii[0] & ~sub.ascii[0]) != 0 || (sup.ascii[1] & ~sub.ascii[1]) != 0 { return false }
		return len(sup.ranges) == 0 || ranges_subset(sup.ranges, sub.ranges)
	}
	if !sub.negated && sup.negated {
		if (sub.ascii[0] & sup.ascii[0]) != 0 || (sub.ascii[1] & sup.ascii[1]) != 0 { return false }
		return ranges_disjoint(sub.ranges, sup.ranges)
	}
	return false
}

@(private = "file", require_results)
class_equal :: proc "contextless" (a, b: ^Char_Class) -> bool {
	if a == b { return true }
	if a.negated != b.negated || a.ascii != b.ascii || len(a.ranges) != len(b.ranges) { return false }
	for i in 0 ..< len(a.ranges) {
		if a.ranges[i] != b.ranges[i] { return false }
	}
	return true
}

@(private = "file", require_results)
leading_greedy_class_at :: proc "contextless" (p: ^Program, start_pc: int, hops, choice_depth: int) -> (class_idx: int, ok: bool) {
	pc := start_pc
	h := hops
	prefixed_char := i32(-1)
	prefixed_class := -1
	check_prefix :: #force_inline proc "contextless" (p: ^Program, cid: int, pref_ch: i32, pref_cls: int) -> bool {
		if pref_ch >= 0 && !class_contains_byte(&p.classes[cid], u8(pref_ch)) { return false }
		if pref_cls >= 0 && !class_is_subset(&p.classes[pref_cls], &p.classes[cid]) { return false }
		return true
	}
	for steps := 0; steps < 32 && pc >= 0 && pc < len(p.insts); steps += 1 {
		inst := p.insts[pc]
		#partial switch inst.op {
		case .Emit:
			pc += 1
		case .Cap_Start:
			if inst.a != 0 { return -1, false }
			pc += 1
		case .Jmp:
			pc = int(inst.a)
		case .Call:
			if h >= 4 { return -1, false }
			rid := u16(inst.a)
			if int(rid) >= len(p.rules) || (p.has_skip && rid == p.skip_rule) { return -1, false }
			h += 1
			pc = int(p.rules[rid].entry_pc)
		case .Char:
			if prefixed_char >= 0 || prefixed_class >= 0 { return -1, false }
			prefixed_char = inst.a
			pc += 1
		case .Class:
			if prefixed_char >= 0 || prefixed_class >= 0 { return -1, false }
			if int(inst.a) < 0 || int(inst.a) >= len(p.classes) { return -1, false }
			prefixed_class = int(inst.a)
			pc += 1
		case .Test_Char, .Test_Class:
			// Choice peephole: follow both guarded and alternate branches when no prefix has been consumed.
			if prefixed_char >= 0 || prefixed_class >= 0 || choice_depth >= 8 { return -1, false }
			c1, ok1 := leading_greedy_class_at(p, pc + 1, h, choice_depth + 1)
			if !ok1 { return -1, false }
			c2, ok2 := leading_greedy_class_at(p, int(inst.b), h, choice_depth + 1)
			if !ok2 || !class_equal(&p.classes[c1], &p.classes[c2]) { return -1, false }
			return c1, true
		case .Choice:
			if prefixed_char >= 0 || prefixed_class >= 0 || choice_depth >= 8 { return -1, false }
			c1, ok1 := leading_greedy_class_at(p, pc + 1, h, choice_depth + 1)
			if !ok1 { return -1, false }
			c2, ok2 := leading_greedy_class_at(p, int(inst.a), h, choice_depth + 1)
			if !ok2 || !class_equal(&p.classes[c1], &p.classes[c2]) { return -1, false }
			return c1, true
		case .Span_Class:
			cid := int(inst.a)
			if inst.b >= 0 && cid >= 0 && cid < len(p.classes) && check_prefix(p, cid, prefixed_char, prefixed_class) {
				return cid, true
			}
			return -1, false
		case:
			return -1, false
		}
	}
	return -1, false
}

// If `rule_id` unconditionally begins with a possessive `Span_Class` (`*`, `+`, `{m,}`),
// optionally preceded by a single char/class that is a subset of the span class, or a uniform
// choice whose branches share the same leading greedy class, returns that class index.
// When `match_at` fails at `pos`, any suffix inside that contiguous run reaches the same end
// offset and fails identically, so `search()` can skip straight past the run in O(1) per byte.
@(require_results)
leading_greedy_class :: proc "contextless" (p: ^Program, rule_id: u16) -> (class_idx: int, ok: bool) {
	if p == nil || int(rule_id) >= len(p.rules) { return -1, false }
	return leading_greedy_class_at(p, int(p.rules[rule_id].entry_pc), 0, 0)
}

// Advances `pos` past all contiguous bytes matching `p.classes[class_idx]` starting at `pos`.
@(require_results)
advance_class_run :: proc "contextless" (p: ^Program, class_idx: int, input: string, pos: int) -> int {
	if p == nil || class_idx < 0 || class_idx >= len(p.classes) { return pos }
	cc := &p.classes[class_idx]
	cur := pos
	for cur < len(input) {
		w, ok := class_match(cc, input, cur)
		if !ok || w <= 0 { break }
		cur += w
	}
	return cur
}

// Matches `rule_id` across the entire `input`.
// For non-lexical syntax rules (`<-`) in grammars defining `%skip`, leading and trailing `%skip`
// runs are automatically consumed around the match before verifying EOF.
@(require_results)
match_full :: proc(p: ^Program, s: ^Scratch, input: string, rule_id: u16, emit: bool, limits: Limits = {}) -> Run_Result {
	memo_enabled, max_slab_events, err_res, ok := match_preflight(p, s, input, 0, rule_id, limits)
	if !ok { return err_res }

	pos, steps := 0, u64(0)
	wrap_skip := p.has_skip && p.skip_pc >= 0 && !p.rules[rule_id].is_lexical

	if wrap_skip {
		r_lead := vm_exec(p, s, input, 0, int(p.skip_pc), rule_id, 1, limits, steps, false, 0, false)
		steps = r_lead.steps_used
		if r_lead.status != .Ok { return r_lead }
		pos = r_lead.end_pos
		clear(&s.calls); clear(&s.choices); clear(&s.cap_stack)
	}

	res := vm_run(p, s, input, pos, rule_id, emit, limits, steps, memo_enabled, max_slab_events)
	if res.status != .Ok { return res }
	steps = res.steps_used
	end_pos := res.end_pos

	if wrap_skip && end_pos < len(input) {
		clear(&s.calls); clear(&s.choices); clear(&s.cap_stack)
		r_trail := vm_exec(p, s, input, end_pos, int(p.skip_pc), rule_id, 1, limits, steps, false, 0, false)
		steps = r_trail.steps_used
		if r_trail.status != .Ok {
			clear(&s.events)
			if res.furthest_pos > r_trail.furthest_pos {
				r_trail.furthest_pos, r_trail.furthest_rule = res.furthest_pos, res.furthest_rule
				r_trail.expected_pcs, r_trail.expected_len = res.expected_pcs, res.expected_len
				r_trail.expected_eof, r_trail.expected_more = res.expected_eof, res.expected_more
			}
			return r_trail
		}
		end_pos = r_trail.end_pos
	}

	if end_pos != len(input) {
		clear(&s.events)
		if end_pos > res.furthest_pos {
			return Run_Result{
				status = .No_Match, end_pos = end_pos, furthest_pos = end_pos, furthest_rule = rule_id,
				steps_used = steps, expected_eof = true,
			}
		}
		eof := res.expected_eof || end_pos == res.furthest_pos
		return Run_Result{
			status = .No_Match, end_pos = end_pos, furthest_pos = res.furthest_pos, furthest_rule = res.furthest_rule,
			steps_used = steps, expected_pcs = res.expected_pcs, expected_len = res.expected_len,
			expected_eof = eof, expected_more = res.expected_more,
		}
	}

	res.end_pos, res.steps_used = end_pos, steps
	return res
}

@(private = "file", require_results)
prepare_memo :: proc(p: ^Program, s: ^Scratch, limits: Limits, keep_memo := false) -> (enabled: bool, max_slab_events: int, ok: bool) {
	if !p.has_memo || limits.max_memo_bytes < 0 { return false, 0, true }
	table_bytes := MEMO_SLOTS * size_of(Memo_Entry)
	budget := limits.max_memo_bytes if limits.max_memo_bytes > 0 else DEFAULT_MEMO_BYTES
	if budget < table_bytes { return false, 0, true }
	if len(s.memo) == 0 {
		tbl, aerr := make([]Memo_Entry, MEMO_SLOTS, s.alloc)
		if aerr != nil { return false, 0, false }
		s.memo, s.memo_gen = tbl, 1
	}
	return true, min((budget - table_bytes) / size_of(Event), int(max(u16))), true
}

@(private = "file", require_results)
memo_slot :: #force_inline proc "contextless" (rule_id: u16, pos: int) -> int {
	h := u64(u32(pos)) * 0x9E3779B97F4A7C15 ~ (u64(rule_id) * 0xBF58476D1CE4E5B9)
	return int((h >> 32) ~ h) & MEMO_MASK
}

@(private = "file", require_results)
memo_base_key :: #force_inline proc "contextless" (gen: u16, rule_id: u16, pos: int) -> u64 {
	return (u64(gen) << 48) | (u64(rule_id) << 32) | u64(u32(pos))
}

@(private = "file")
memo_store_fail :: #force_inline proc "contextless" (s: ^Scratch, rule_id: u16, pos: int) {
	s.memo[memo_slot(rule_id, pos)] = Memo_Entry{key = memo_base_key(s.memo_gen, rule_id, pos), end_pos = -1}
}

@(private = "file")
memo_store_ok :: proc(s: ^Scratch, rule_id: u16, start_pos, end_pos: int, ev_start: u32, need_events: bool, max_slab_events: int) {
	slot := memo_slot(rule_id, start_pos)
	entry := Memo_Entry{key = memo_base_key(s.memo_gen, rule_id, start_pos), end_pos = i32(end_pos)}
	if need_events {
		ev_count := len(s.events) - int(ev_start)
		if ev_count <= 0 {
			entry.key |= MEMO_HAS_EVENTS_BIT
		} else if ev_count <= max_slab_events && ev_count <= int(max(u16)) {
			if len(s.memo_events) + ev_count > max_slab_events {
				// Slab is full: reset slab and invalidate only multi-event entries, preserving failures & 0-event hits.
				clear(&s.memo_events)
				for &me in s.memo {
					if me.ev_n > 0 { me.key &= ~MEMO_HAS_EVENTS_BIT; me.ev_n = 0 }
				}
			}
			ev_lo := u16(len(s.memo_events))
			if _, aerr := append(&s.memo_events, ..s.events[ev_start:]); aerr == nil {
				entry.key |= MEMO_HAS_EVENTS_BIT
				entry.ev_lo, entry.ev_n = ev_lo, u16(ev_count)
			}
		}
	}
	s.memo[slot] = entry
}

@(private = "file", require_results)
class_match :: #force_inline proc "contextless" (cc: ^Char_Class, input: string, pos: int) -> (width: int, ok: bool) {
	if pos >= len(input) { return 0, false }
	b := input[pos]
	if b < 0x80 { return 1, ((cc.ascii[b >> 6] & (u64(1) << (b & 63))) != 0) != cc.negated }
	r, w := utf8.decode_rune_in_string(input[pos:])
	in_set := false
	if !(r == utf8.RUNE_ERROR && w == 1) {
		for rng in cc.ranges { if r >= rng.lo && r <= rng.hi { in_set = true; break } }
	}
	return max(w, 1), in_set != cc.negated
}

@(private = "file")
Expected_Tracker :: struct {
	pcs:  [8]i32,
	len:  u8,
	more: bool,
}

@(private = "file", cold)
is_expected_op :: proc "contextless" (op: Op) -> bool {
	#partial switch op {
	case .Char, .Span, .Class, .Any, .Regex, .Span_Class, .Test_Char, .Test_Class:
		return true
	}
	return false
}

@(private = "file", cold)
record_expected :: #force_no_inline proc "contextless" (exp: ^Expected_Tracker, insts: []Inst, pc: i32, reset: bool) {
	if reset { exp.len = 0; exp.more = false }
	if pc < 0 || int(pc) >= len(insts) || !is_expected_op(insts[pc].op) { return }
	for i in 0 ..< int(exp.len) {
		if exp.pcs[i] == pc { return }
	}
	if int(exp.len) < len(exp.pcs) {
		exp.pcs[exp.len] = pc
		exp.len += 1
	} else {
		exp.more = true
	}
}

@(private = "file", cold, require_results)
vm_abort :: #force_no_inline proc "contextless" (status: Status, furthest_pos, start: int, furthest_rule: u16, steps: u64, exp: ^Expected_Tracker = nil) -> Run_Result {
	r := Run_Result{status = status, furthest_pos = max(furthest_pos, start), furthest_rule = furthest_rule, steps_used = steps}
	if exp != nil && furthest_pos >= start {
		r.expected_pcs, r.expected_len, r.expected_more = exp.pcs, exp.len, exp.more
	}
	return r
}

@(private = "file", require_results)
vm_push_event :: #force_inline proc(s: ^Scratch, ev: Event, max_events: int) -> Status {
	if max_events > 0 && len(s.events) >= max_events { return .Events_Limit }
	_, aerr := append(&s.events, ev)
	return .Memory if aerr != nil else .Ok
}

@(private = "file", require_results)
vm_rechunk :: #force_inline proc "contextless" (steps, max_steps: u64) -> (chunk_size, chunk: u32) {
	cs := u32(min(u64(STEP_CHUNK), max_steps - steps)) if max_steps > 0 else STEP_CHUNK
	return cs, cs
}

@(private = "file", cold, require_results)
vm_fail :: #force_no_inline proc(
	s: ^Scratch,
	insts: []Inst,
	fail_pc: i32,
	memo_enabled: bool,
	pos, pc: ^int,
	suppress_depth: ^i32,
	cur_rule: ^u16,
	in_skip: ^bool,
	furthest_pos: ^int,
	furthest_rule: ^u16,
	exp: ^Expected_Tracker,
	$EMIT: bool,
) -> bool {
	if !in_skip^ {
		if pos^ > furthest_pos^ {
			furthest_pos^, furthest_rule^ = pos^, cur_rule^
			record_expected(exp, insts, fail_pc, reset = true)
		} else if pos^ == furthest_pos^ {
			record_expected(exp, insts, fail_pc, reset = false)
		}
	}
	if len(s.choices) == 0 { return false }
	ch := pop(&s.choices)
	if memo_enabled {
		for i := len(s.calls) - 1; i >= int(ch.call_depth); i -= 1 {
			if cf := s.calls[i]; cf.memo_active { memo_store_fail(s, cf.rule_id, int(cf.start_pos)) }
		}
	}
	pos^, pc^ = int(ch.pos), int(ch.alt_pc)
	when EMIT {
		resize(&s.events, int(ch.ev_len))
		suppress_depth^ = ch.suppress_depth
	}
	resize(&s.cap_stack, int(ch.cap_depth))
	resize(&s.calls, int(ch.call_depth))
	cur_rule^ = ch.cur_rule & ~CHOICE_IN_SKIP_BIT
	in_skip^ = (ch.cur_rule & CHOICE_IN_SKIP_BIT) != 0
	return true
}

@(private = "file", require_results)
vm_exec :: proc(
	p: ^Program,
	s: ^Scratch,
	input: string,
	start, entry_pc: int,
	entry_rule: u16,
	init_suppress: i32,
	limits: Limits,
	initial_steps: u64,
	memo_enabled: bool,
	max_slab_events: int,
	$EMIT: bool,
) -> Run_Result {
	n := len(input)
	insts, bytes_pool, classes, rules := p.insts, p.bytes, p.classes, p.rules

	max_depth := limits.max_depth if limits.max_depth > 0 else DEFAULT_MAX_DEPTH
	max_steps := limits.max_steps if limits.max_steps > 0 else DEFAULT_MAX_STEPS
	cancel := limits.cancel
	steps := initial_steps
	if cancel != nil && intrinsics.atomic_load_explicit(cancel, .Relaxed) != 0 {
		return vm_abort(.Cancelled, start, start, entry_rule, steps)
	}
	if max_steps > 0 && steps >= max_steps { return vm_abort(.Steps_Limit, start, start, entry_rule, steps) }

	chunk_size, chunk := vm_rechunk(steps, max_steps)
	pc, pos, cur_rule, suppress_depth, furthest_pos, furthest_rule := entry_pc, start, entry_rule, init_suppress, -1, entry_rule
	in_skip := p.has_skip && entry_rule == p.skip_rule
	exp: Expected_Tracker

	for {
		if chunk == 0 {
			steps += u64(chunk_size)
			if cancel != nil && intrinsics.atomic_load_explicit(cancel, .Relaxed) != 0 {
				return vm_abort(.Cancelled, furthest_pos, start, furthest_rule, steps)
			}
			if max_steps > 0 && steps >= max_steps { return vm_abort(.Steps_Limit, furthest_pos, start, furthest_rule, steps) }
			chunk_size, chunk = vm_rechunk(steps, max_steps)
		}
		chunk -= 1

		inst := insts[pc]
		failed := false

		switch inst.op {
		case .Char:
			if pos < n && input[pos] == u8(inst.a) { pos += 1; pc += 1 } else { failed = true }
		case .Span:
			slen := int(inst.b)
			if slen <= n - pos && input[pos] == bytes_pool[inst.a] && input[pos : pos + slen] == bytes_pool[inst.a : int(inst.a) + slen] {
				pos += slen; pc += 1
			} else {
				failed = true
			}
		case .Class:
			if w, ok := class_match(&classes[inst.a], input, pos); ok { pos += w; pc += 1 } else { failed = true }
		case .Any:
			if pos < n { _, w := utf8.decode_rune_in_string(input[pos:]); pos += max(w, 1); pc += 1 } else { failed = true }

		case .Regex:
			// Flush accumulated steps before this instruction, then delegate remaining budget to regex engine.
			steps += u64(chunk_size - chunk - 1)
			if cancel != nil && intrinsics.atomic_load_explicit(cancel, .Relaxed) != 0 {
				return vm_abort(.Cancelled, furthest_pos, start, furthest_rule, steps)
			}
			if max_steps > 0 && steps >= max_steps { return vm_abort(.Steps_Limit, furthest_pos, start, furthest_rule, steps) }
			rem := max_steps - steps if max_steps > 0 else u64(0)
			caps: [2]int
			found: bool
			rerr: regex.Error
			full := (inst.b & 1) != 0
			check_start := (inst.b & 2) != 0
			if full {
				found, rerr = regex.search(&p.regexes[inst.a], input, pos, caps[:], &s.regex_scratch, rem)
			} else {
				found, rerr = regex.search(&p.regexes[inst.a], input[pos:], 0, caps[:], &s.regex_scratch, rem)
			}
			steps += max(s.regex_scratch.spent, u64(1))
			if rerr.kind == .Steps { return vm_abort(.Steps_Limit, furthest_pos, start, furthest_rule, steps) }
			if rerr.kind == .Memory { return vm_abort(.Memory, furthest_pos, start, furthest_rule, steps) }
			if max_steps > 0 && steps > max_steps { return vm_abort(.Steps_Limit, furthest_pos, start, furthest_rule, steps) }
			chunk_size, chunk = vm_rechunk(steps, max_steps)
			if found && (!check_start || caps[0] == (pos if full else 0)) {
				pos = caps[1] if full else pos + caps[1]
				pc += 1
			} else {
				failed = true
			}

		case .Span_Class:
			cc := &classes[inst.a]
			min_c := int(inst.b)
			start_pos := pos
			matched_count := 0
			a0, a1 := cc.ascii[0], cc.ascii[1]
			if cc.negated { a0, a1 = ~a0, ~a1 }
			ascii_only := !cc.negated && len(cc.ranges) == 0
			need_count := !ascii_only && min_c > 1
			base_steps := steps + u64(chunk_size - chunk - 1)
			span_loop: for pos < n {
				chunk_end := pos + min(n - pos, 16384)
				if ascii_only {
					for pos < chunk_end {
						b := input[pos]
						if b >= 0x80 || ((a0 if b < 64 else a1) & (u64(1) << (b & 63))) == 0 { break span_loop }
						pos += 1
					}
				} else if need_count {
					for pos < chunk_end {
						b := input[pos]
						if b < 0x80 {
							if ((a0 if b < 64 else a1) & (u64(1) << (b & 63))) == 0 { break span_loop }
							pos += 1
						} else {
							w, ok := class_match(cc, input, pos)
							if !ok { break span_loop }
							pos += w
						}
						matched_count += 1
					}
				} else {
					for pos < chunk_end {
						b := input[pos]
						if b < 0x80 {
							if ((a0 if b < 64 else a1) & (u64(1) << (b & 63))) == 0 { break span_loop }
							pos += 1
						} else {
							w, ok := class_match(cc, input, pos)
							if !ok { break span_loop }
							pos += w
						}
					}
				}
				if pos < n {
					cur_steps := base_steps + (u64(pos - start_pos) >> 6)
					if cancel != nil && intrinsics.atomic_load_explicit(cancel, .Relaxed) != 0 {
						return vm_abort(.Cancelled, furthest_pos, start, furthest_rule, cur_steps)
					}
					if max_steps > 0 && cur_steps >= max_steps {
						return vm_abort(.Steps_Limit, furthest_pos, start, furthest_rule, cur_steps)
					}
				}
			}
			if byte_steps := u64(pos - start_pos) >> 6; byte_steps > 0 {
				steps = base_steps + byte_steps
				if cancel != nil && intrinsics.atomic_load_explicit(cancel, .Relaxed) != 0 {
					return vm_abort(.Cancelled, furthest_pos, start, furthest_rule, steps)
				}
				if max_steps > 0 && steps > max_steps {
					return vm_abort(.Steps_Limit, furthest_pos, start, furthest_rule, steps)
				}
				chunk_size, chunk = vm_rechunk(steps, max_steps)
			}
			short := (matched_count < min_c) if need_count else (pos - start_pos < min_c)
			if min_c > 0 && short { failed = true } else { pc += 1 }

		case .Test_Char, .Test_Class:
			matched: bool
			if inst.op == .Test_Char {
				matched = pos < n && input[pos] == u8(inst.a)
			} else {
				_, matched = class_match(&classes[inst.a], input, pos)
			}
			if matched {
				pc += 1
			} else {
				if !in_skip {
					if pos > furthest_pos {
						furthest_pos, furthest_rule = pos, cur_rule
						record_expected(&exp, insts, i32(pc), reset = true)
					} else if pos == furthest_pos {
						record_expected(&exp, insts, i32(pc), reset = false)
					}
				}
				pc = int(inst.b)
			}

		case .Choice:
			ev_len := u32(len(s.events)) when EMIT else u32(0)
			packed_rule := cur_rule | (CHOICE_IN_SKIP_BIT if in_skip else 0)
			ch := Choice_Frame{i32(pos), suppress_depth, ev_len, u32(len(s.cap_stack)), u32(len(s.calls)), u16(inst.a), packed_rule}
			if _, aerr := append(&s.choices, ch); aerr != nil {
				return vm_abort(.Memory, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
			}
			when EMIT { if inst.b != 0 { suppress_depth += 1 } }
			if inst.b == 2 { in_skip = true }
			pc += 1

		case .Commit:
			_ = pop(&s.choices)
			pc = int(inst.a)

		case .Partial_Commit:
			top := &s.choices[len(s.choices) - 1]
			if i32(pos) == top.pos {
				// Defensive guard against zero-width repetition loops.
				if inst.b != 0 {
					// Nullable `%skip` loop exit: pop the skip choice without recording a failure at `cur_rule`.
					ch := pop(&s.choices)
					pc = int(ch.alt_pc)
				} else {
					failed = true
				}
			} else {
				packed_rule := cur_rule | (CHOICE_IN_SKIP_BIT if in_skip else 0)
				top.pos, top.cap_depth, top.call_depth, top.cur_rule = i32(pos), u32(len(s.cap_stack)), u32(len(s.calls)), packed_rule
				when EMIT { top.ev_len, top.suppress_depth = u32(len(s.events)), suppress_depth }
				pc = int(inst.a)
			}

		case .Back_Commit:
			ch := pop(&s.choices)
			pos = int(ch.pos)
			when EMIT { resize(&s.events, int(ch.ev_len)); suppress_depth = ch.suppress_depth }
			resize(&s.cap_stack, int(ch.cap_depth))
			resize(&s.calls, int(ch.call_depth))
			cur_rule = ch.cur_rule & ~CHOICE_IN_SKIP_BIT
			in_skip = (ch.cur_rule & CHOICE_IN_SKIP_BIT) != 0
			pc = int(inst.a)

		case .Fail_Twice:
			ch := pop(&s.choices)
			pos = int(ch.pos)
			when EMIT { suppress_depth = ch.suppress_depth }
			cur_rule = ch.cur_rule & ~CHOICE_IN_SKIP_BIT
			in_skip = (ch.cur_rule & CHOICE_IN_SKIP_BIT) != 0
			failed = true
		case .Fail:
			failed = true
		case .Jmp:
			pc = int(inst.a)

		case .Call:
			rid := u16(inst.a)
			rule := &rules[rid]
			if len(s.calls) >= max_depth {
				return vm_abort(.Depth_Limit, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
			}
			can_memo := memo_enabled && rule.memo
			if can_memo {
				need_events := (suppress_depth == 0 && !rule.is_silent) when EMIT else false
				entry := s.memo[memo_slot(rid, pos)]
				if (entry.key & ~MEMO_HAS_EVENTS_BIT) == memo_base_key(s.memo_gen, rid, pos) {
					if entry.end_pos < 0 {
						failed = true
					} else if !need_events || (entry.key & MEMO_HAS_EVENTS_BIT) != 0 {
						when EMIT {
							if need_events && entry.ev_n > 0 {
								if limits.max_events > 0 && int(entry.ev_n) > limits.max_events - len(s.events) {
									return vm_abort(.Events_Limit, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
								}
								ev_lo := int(entry.ev_lo)
								if _, aerr := append(&s.events, ..s.memo_events[ev_lo : ev_lo + int(entry.ev_n)]); aerr != nil {
									return vm_abort(.Memory, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
								}
							}
						}
						pos, pc = int(entry.end_pos), pc + 1
						continue
					}
				}
			}
			if !failed {
				ev_start := u32(len(s.events)) when EMIT else u32(0)
				cf := Call_Frame{i32(pc + 1), i32(pos), suppress_depth, ev_start, rid, cur_rule, can_memo, in_skip}
				if _, call_err := append(&s.calls, cf); call_err != nil {
					return vm_abort(.Memory, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
				}
				when EMIT { if rule.is_silent { suppress_depth += 1 } }
				if p.has_skip && rid == p.skip_rule { in_skip = true }
				if !in_skip && !rule.is_silent { cur_rule = rid }
				pc = int(rule.entry_pc)
			}

		case .Ret, .End:
			if inst.op == .End || len(s.calls) == 0 {
				fp := pos if pos > furthest_pos else furthest_pos
				fr := entry_rule if pos > furthest_pos else furthest_rule
				return Run_Result{status = .Ok, end_pos = pos, furthest_pos = fp, furthest_rule = fr, steps_used = steps + u64(chunk_size - chunk)}
			}
			frame := pop(&s.calls)
			if frame.memo_active {
				need_events := (frame.saved_suppress == 0 && !rules[frame.rule_id].is_silent) when EMIT else false
				memo_store_ok(s, frame.rule_id, int(frame.start_pos), pos, frame.ev_start, need_events, max_slab_events)
			}
			when EMIT { suppress_depth = frame.saved_suppress }
			cur_rule, in_skip, pc = frame.prev_rule, frame.prev_in_skip, int(frame.ret_pc)

		case .Emit:
			when EMIT {
				if suppress_depth == 0 {
					if inst.a < 0 {
						if len(s.events) > 0 && s.events[len(s.events) - 1].kind == .Key { _ = pop(&s.events) }
					} else {
						ev := Event{lo = u32(pos), hi = u32(pos), payload = u32(inst.b), kind = Event_Kind(inst.a)}
						if st := vm_push_event(s, ev, limits.max_events); st != .Ok {
							return vm_abort(st, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
						}
					}
				}
			}
			pc += 1

		case .Cap_Start:
			when EMIT {
				if _, aerr := append(&s.cap_stack, u32(pos)); aerr != nil {
					return vm_abort(.Memory, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
				}
				suppress_depth += 1
			} else {
				if inst.a != 0 {
					if _, aerr := append(&s.cap_stack, u32(pos)); aerr != nil {
						return vm_abort(.Memory, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
					}
				}
			}
			pc += 1

		case .Cap_End:
			ck := Coerce_Kind(inst.a)
			when EMIT {
				lo := pop(&s.cap_stack)
				suppress_depth -= 1
				if ck != .None && ck != .Str && !coerce_valid(input[lo:pos], ck) {
					failed = true
				} else {
					if suppress_depth == 0 {
						ev := Event{lo = lo, hi = u32(pos), kind = .Scalar, coerce = ck}
						if st := vm_push_event(s, ev, limits.max_events); st != .Ok {
							return vm_abort(st, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk))
						}
					}
					pc += 1
				}
			} else {
				if ck != .None && ck != .Str && !coerce_valid(input[pop(&s.cap_stack):pos], ck) { failed = true } else { pc += 1 }
			}
		}

		if failed {
			if !vm_fail(s, insts, i32(pc), memo_enabled, &pos, &pc, &suppress_depth, &cur_rule, &in_skip, &furthest_pos, &furthest_rule, &exp, EMIT) {
				return vm_abort(.No_Match, furthest_pos, start, furthest_rule, steps + u64(chunk_size - chunk), &exp)
			}
		}
	}
}
