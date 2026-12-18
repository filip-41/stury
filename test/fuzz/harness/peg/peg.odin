package fuzz_peg

import "base:runtime"
import "core:c"
import fc "fuzz:harness/common"
import "stury:lib/base/peg"

// Direct fuzzing of `stury:lib/base/peg`: exercises grammar compilation, static analyses,
// bytecode emission, `match_at` / `match_full` in both `emit=true` and `emit=false` modes,
// `FIRST` bitmap soundness, event-stream balance/bounds/key pairing, and memoized vs unmemoized parity.
@(export)
stury_fuzz_peg :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "peg", run_peg)
}

@(private = "file")
Verify_Frame :: struct {
	is_obj:      bool,
	pending_key: bool,
}

@(private = "file")
verify_events :: proc(p: ^peg.Program, subject: string, events: []peg.Event, alloc: runtime.Allocator) {
	stack := make([dynamic]Verify_Frame, 0, 16, alloc)
	defer delete(stack)

	for ev, i in events {
		if ev.lo > ev.hi || int(ev.hi) > len(subject) {
			fc.fuzz_abort("peg: event[%d] span [%d, %d) out of bounds for len=%d", i, ev.lo, ev.hi, len(subject))
		}
		switch ev.kind {
		case .Open_Obj, .Open_Arr:
			if len(stack) > 0 && stack[len(stack) - 1].is_obj && stack[len(stack) - 1].pending_key {
				stack[len(stack) - 1].pending_key = false
			}
			append(&stack, Verify_Frame{is_obj = (ev.kind == .Open_Obj)})
		case .Close:
			if len(stack) == 0 {
				fc.fuzz_abort("peg: unbalanced Close at event[%d]", i)
			}
			if stack[len(stack) - 1].is_obj && stack[len(stack) - 1].pending_key {
				fc.fuzz_abort("peg: orphaned Key before Close at event[%d]", i)
			}
			_ = pop(&stack)
		case .Key:
			if int(ev.payload) >= len(p.keys) {
				fc.fuzz_abort("peg: Key payload %d out of range (%d)", ev.payload, len(p.keys))
			}
			if len(stack) == 0 || !stack[len(stack) - 1].is_obj {
				fc.fuzz_abort("peg: Key outside Open_Obj at event[%d]", i)
			}
			if stack[len(stack) - 1].pending_key {
				fc.fuzz_abort("peg: consecutive Key without value at event[%d]", i)
			}
			stack[len(stack) - 1].pending_key = true
		case .Const:
			if int(ev.payload) >= len(p.consts) {
				fc.fuzz_abort("peg: Const payload %d out of range (%d)", ev.payload, len(p.consts))
			}
			if len(stack) > 0 && stack[len(stack) - 1].is_obj && stack[len(stack) - 1].pending_key {
				stack[len(stack) - 1].pending_key = false
			}
		case .Scalar:
			if ev.coerce != .None && !peg.coerce_valid(subject[ev.lo:ev.hi], ev.coerce) {
				fc.fuzz_abort("peg: emitted Scalar failed coerce_valid(%v)", ev.coerce)
			}
			if len(stack) > 0 && stack[len(stack) - 1].is_obj && stack[len(stack) - 1].pending_key {
				stack[len(stack) - 1].pending_key = false
			}
		}
	}
	if len(stack) != 0 {
		fc.fuzz_abort("peg: unclosed container events (depth=%d)", len(stack))
	}
}

@(private = "file")
run_peg :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	opts_b, _ := fc.cursor_u8(cur)
	rule_b, _ := fc.cursor_u8(cur)
	gram_bytes, subj_bytes := fc.cursor_split_nul(cur)
	if len(gram_bytes) > 2048 || len(subj_bytes) > 4096 {
		return
	}

	grammar := string(gram_bytes)
	subject := string(subj_bytes)

	prog, cerr, ok := peg.compile(grammar, alloc)
	if !ok {
		peg.error_destroy(&cerr, alloc)
		return
	}
	defer peg.destroy_program(prog)

	s: peg.Scratch
	if !peg.scratch_init(&s, alloc) {
		return
	}
	defer peg.scratch_destroy(&s)

	rule_id := prog.entry_rule
	if (opts_b & 0x01) != 0 && len(prog.rules) > 0 {
		rule_id = u16(int(rule_b) % len(prog.rules))
	}
	start := int(opts_b >> 2) % (len(subject) + 1)
	memo_bytes := 64 * 1024 + 256 if (opts_b & 0x02) != 0 else 0

	lim := peg.Limits{
		max_steps      = 10_000,
		max_depth      = 128,
		max_events     = 2048,
		max_memo_bytes = memo_bytes,
	}

	// 1. `match_at`: compare `emit=true` vs `emit=false`.
	r_at_emit := peg.match_at(prog, &s, subject, start, rule_id, true, lim)
	if r_at_emit.status == .Ok {
		if r_at_emit.steps_used > lim.max_steps {
			fc.fuzz_abort("peg: match_at steps_used=%d > max_steps=%d", r_at_emit.steps_used, lim.max_steps)
		}
		if r_at_emit.end_pos < start || r_at_emit.end_pos > len(subject) {
			fc.fuzz_abort("peg: match_at end_pos=%d out of [%d, %d]", r_at_emit.end_pos, start, len(subject))
		}
		verify_events(prog, subject, s.events[:], alloc)
	}

	r_at_noemit := peg.match_at(prog, &s, subject, start, rule_id, false, lim)
	if (r_at_emit.status == .Ok || r_at_emit.status == .No_Match) &&
		(r_at_noemit.status == .Ok || r_at_noemit.status == .No_Match) {
		if r_at_emit.status != r_at_noemit.status || (r_at_emit.status == .Ok && r_at_emit.end_pos != r_at_noemit.end_pos) {
			fc.fuzz_abort(
				"peg: match_at emit=%v(%d) != noemit=%v(%d)",
				r_at_emit.status, r_at_emit.end_pos, r_at_noemit.status, r_at_noemit.end_pos,
			)
		}
	}

	// Verify FIRST-set soundness on non-empty `match_at` hits.
	if r_at_noemit.status == .Ok && r_at_noemit.end_pos > start && start < len(subject) {
		if !peg.first_contains(prog.rules[rule_id].first, subject[start]) {
			fc.fuzz_abort("peg: FIRST bitmap missed byte 0x%02x for rule %q", subject[start], prog.rules[rule_id].name)
		}
	}

	// 2. `match_full`: compare `emit=true` vs `emit=false` and memoized vs unmemoized (both status & events).
	r_full_emit := peg.match_full(prog, &s, subject, rule_id, true, lim)
	memo_events: []peg.Event
	memo_copied := false
	if r_full_emit.status == .Ok {
		if r_full_emit.steps_used > lim.max_steps {
			fc.fuzz_abort("peg: match_full steps_used=%d > max_steps=%d", r_full_emit.steps_used, lim.max_steps)
		}
		if r_full_emit.end_pos != len(subject) {
			fc.fuzz_abort("peg: match_full returned Ok with end_pos=%d != len=%d", r_full_emit.end_pos, len(subject))
		}
		verify_events(prog, subject, s.events[:], alloc)
		if prog.has_memo {
			if len(s.events) == 0 {
				memo_copied = true
			} else if cp, aerr := make([]peg.Event, len(s.events), alloc); aerr == nil {
				copy(cp, s.events[:])
				memo_events = cp
				memo_copied = true
			}
		}
	}
	defer if len(memo_events) > 0 {
		delete(memo_events, alloc)
	}

	r_full_noemit := peg.match_full(prog, &s, subject, rule_id, false, lim)
	if (r_full_emit.status == .Ok || r_full_emit.status == .No_Match) &&
		(r_full_noemit.status == .Ok || r_full_noemit.status == .No_Match) {
		if r_full_emit.status != r_full_noemit.status {
			fc.fuzz_abort("peg: match_full emit=%v != noemit=%v", r_full_emit.status, r_full_noemit.status)
		}
	}

	if prog.has_memo {
		lim_nomemo := lim
		lim_nomemo.max_memo_bytes = -1
		r_nomemo_emit := peg.match_full(prog, &s, subject, rule_id, true, lim_nomemo)
		if (r_full_emit.status == .Ok || r_full_emit.status == .No_Match) &&
			(r_nomemo_emit.status == .Ok || r_nomemo_emit.status == .No_Match) {
			if r_full_emit.status != r_nomemo_emit.status {
				fc.fuzz_abort("peg: memo emit=%v != nomemo emit=%v", r_full_emit.status, r_nomemo_emit.status)
			}
			if r_full_emit.status == .Ok && memo_copied {
				if len(memo_events) != len(s.events) {
					fc.fuzz_abort("peg: memo event count %d != nomemo %d", len(memo_events), len(s.events))
				}
				for i in 0 ..< len(memo_events) {
					if memo_events[i] != s.events[i] {
						fc.fuzz_abort("peg: memo event[%d] != nomemo event[%d]", i, i)
					}
				}
			}
		}

		r_nomemo := peg.match_full(prog, &s, subject, rule_id, false, lim_nomemo)
		if (r_full_noemit.status == .Ok || r_full_noemit.status == .No_Match) &&
			(r_nomemo.status == .Ok || r_nomemo.status == .No_Match) {
			if r_full_noemit.status != r_nomemo.status {
				fc.fuzz_abort("peg: memo=%v != nomemo=%v", r_full_noemit.status, r_nomemo.status)
			}
		}
	}
}
