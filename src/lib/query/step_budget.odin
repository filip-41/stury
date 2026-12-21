package query

import "base:intrinsics"

// Shared step-budget and atomic cancellation counter for query evaluators (`sql`, `jsonpath`, `xpath`).

Step_Status :: enum u8 {
	Ok,
	Stopped,
	Exceeded,
}

Step_Budget :: struct {
	used:      u64, // steps accepted when caller uses count_used = true (XPath)
	left:      u64,  // steps remaining in the current chunk before next cancel check / refill
	rem:       u64,  // steps remaining beyond `left` (unused when `unlimited`)
	chunk:     u64,  // refill chunk size when `cancel != nil`
	cancel:    ^u32,
	active:    bool, // true when `limit > 0 || cancel != nil`
	unlimited: bool, // true when `limit == 0 && cancel != nil`
}

step_budget_init :: #force_inline proc "contextless" (
	limit: u64,
	cancel: ^u32,
	chunk: u64 = 256,
	check_cancel_immediately := true,
) -> Step_Budget {
	c := max(chunk, 1)
	active := limit > 0 || cancel != nil
	unlimited := limit == 0 && cancel != nil
	left := limit
	rem := u64(0)
	if cancel != nil {
		if check_cancel_immediately {
			left = 0
			rem = limit
		} else if unlimited {
			left = c
		} else {
			left = min(limit, c)
			rem = limit - left
		}
	}
	return {
		left      = left,
		rem       = rem,
		chunk     = c,
		cancel    = cancel,
		active    = active,
		unlimited = unlimited,
	}
}

@(private = "file")
step_budget_take_default :: #force_inline proc "contextless" (sb: ^Step_Budget) -> Step_Status {
	return step_budget_take_opts(sb, true, false)
}

@(private = "file")
step_budget_take_opts :: #force_inline proc "contextless" (
	sb: ^Step_Budget,
	$check_active: bool,
	$count_used: bool,
) -> Step_Status {
	when check_active {
		if !sb.active {
			return .Ok
		}
	}
	if intrinsics.expect(sb.left == 0, false) {
		st := step_budget_refill(sb)
		when count_used {
			if st == .Ok {
				sb.used += 1
			}
		}
		return st
	}
	sb.left -= 1
	when count_used {
		sb.used += 1
	}
	return .Ok
}

step_budget_take :: proc{step_budget_take_default, step_budget_take_opts}

@(private = "file", cold)
step_budget_refill :: #force_no_inline proc "contextless" (sb: ^Step_Budget) -> Step_Status {
	if sb.cancel != nil && intrinsics.atomic_load_explicit(sb.cancel, .Relaxed) != 0 {
		return .Stopped
	}
	if sb.unlimited {
		sb.left = sb.chunk - 1
		return .Ok
	}
	if sb.rem == 0 {
		return .Exceeded
	}
	c := min(sb.rem, sb.chunk) if sb.cancel != nil else sb.rem
	sb.left = c - 1
	sb.rem -= c
	return .Ok
}

step_budget_remaining :: #force_inline proc "contextless" (sb: ^Step_Budget) -> (rem: u64, limited: bool) {
	if !sb.active || sb.unlimited {
		return 0, false
	}
	return sb.left + sb.rem, true
}

step_budget_restore :: #force_inline proc "contextless" (sb: ^Step_Budget, rem: u64) {
	if !sb.active || sb.unlimited {
		return
	}
	if sb.cancel != nil {
		sb.left = 0
		sb.rem = rem
	} else {
		sb.left = rem
		sb.rem = 0
	}
}

step_budget_spend :: #force_inline proc "contextless" (sb: ^Step_Budget, spent: u64) {
	if !sb.active || sb.unlimited {
		return
	}
	if spent >= sb.left {
		rem_spent := spent - sb.left
		sb.left = 0
		sb.rem = 0 if rem_spent >= sb.rem else sb.rem - rem_spent
	} else {
		sb.left -= spent
	}
}

// Debits `n` steps from `steps` (when non-nil and active) and fails `h` with `.Budget` (`.Steps`) on stop/exhaustion.
@(private)
step_budget_charge :: #force_inline proc(h: ^Heap, steps: ^Step_Budget, op: Op, n: u64 = 1) -> Status {
	if steps == nil || !steps.active || n == 0 {
		return .Ok
	}
	if n > 1 && !steps.unlimited {
		rem, limited := step_budget_remaining(steps)
		if limited && n > rem {
			step_budget_spend(steps, rem)
			_ = fail(h, .Budget, op)
			h.err.budget = .Steps
			return .Error
		}
		step_budget_spend(steps, n - 1)
	}
	if step_budget_take(steps) != .Ok {
		_ = fail(h, .Budget, op)
		h.err.budget = .Steps
		return .Error
	}
	return .Ok
}
