// Held-value helpers (`eval_value_held`, `for_val_members`, and `unevaluatedProperties`) for `check_value`.
package check

import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
eval_value_held :: proc(h: ^Checker, owner: ^Record, v: rules.Value, depth: int) -> bool {
	u := &h.plan.uses[owner.meta]
	all_ok := true
	emit := h.sink != nil && !h.quiet
	dups_reported := false
	target := Value_Target{v, depth}
	for &ap in u.applies {
		if h.fatal != .None { return false }
		if !eval_apply(h, target, owner, &ap, 0, emit, &dups_reported) {
			all_ok = false
			if !emit { return false }
		}
	}
	return all_ok
}

@(private)
Value_Target :: struct {
	v:     rules.Value,
	depth: int,
}

@(private)
val_object_has_key :: proc "contextless" (members: []rules.Member_Value, want: string) -> bool {
	for m in members {
		if m.key == want { return true }
	}
	return false
}

@(private)
for_val_members :: #force_inline proc(
	h: ^Checker, src: Value_Target, owner: ^Record, ap: ^Apply, emit: bool, dups_reported: ^bool, extra: $E,
	$visit: proc(h: ^Checker, src: Value_Target, owner: ^Record, ap: ^Apply, emit: bool, extra: E, key_str: string, val: rules.Value) -> (ok, stop: bool),
) -> bool {
	raw := src.v.([]rules.Member_Value)
	resolved, use_raw, dup_failed, rok := resolve_val_members(h, raw, owner, emit, report_dups = !dups_reported^)
	dups_reported^ = true
	if !rok { return false }
	defer if !use_raw { free_val_members(resolved, h.scratch) }
	if dup_failed && !emit { return false }
	count := len(raw) if use_raw else len(resolved)
	ok := !dup_failed
	for i in 0 ..< count {
		if !charge_step_one(h) { return false }
		key_str := raw[i].key if use_raw else resolved[i].key
		val := raw[i].value if use_raw else resolved[i].val
		res, stop := visit(h, src, owner, ap, emit, extra, key_str, val)
		if !res { ok = false }
		if stop { return false }
	}
	return ok
}

@(private)
lookup_val_member :: proc(row: rules.Value, name: string, dups: tape.Duplicates) -> (val: rules.Value, found: bool) {
	#partial switch x in row {
	case []rules.Member_Value:
		if dups == .First {
			for m in x {
				if m.key == name { return m.value, true }
			}
			return nil, false
		}
		for i := len(x) - 1; i >= 0; i -= 1 {
			if x[i].key == name { return x[i].value, true }
		}
	case rules.Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) || x.doc.nodes[x.node].kind != .Object {
			return nil, false
		}
		vn, p := tape.member(tape.Reader{doc = x.doc}, x.node, name, dups)
		if p == .Found {
			return rules.Node_Ref{doc = x.doc, node = vn}, true
		}
	}
	return nil, false
}

@(private)
eval_value_unevaluated_properties :: proc(h: ^Checker, src: Value_Target, owner: ^Record, ap: ^Apply, emit: bool, dups_reported: ^bool) -> bool {
	s := ap.evals
	if s.all_members { return true }
	c := Eval_Collector{statics = make([dynamic]^Static_Eval, h.scratch)}
	defer delete(c.statics)
	if len(s.inner) > 0 {
		gather_inner_parts(h, src, s.inner, &c)
		if h.fatal != .None { return false }
		if c.all_eval { return true }
	}
	return for_val_members(h, src, owner, ap, emit, dups_reported, &c, proc(ch: ^Checker, st: Value_Target, ow: ^Record, a: ^Apply, em: bool, col: ^Eval_Collector, key_str: string, val: rules.Value) -> (bool, bool) {
		evaluated, cok := eval_member_covered(ch, a.evals, col.statics[:], key_str)
		if !cok { return false, true }
		if evaluated { return true, false }
		step := [1]tape.Step{tape.Name(key_str)}
		res := subcheck_value(ch, val, a.record, step[:], ow, quiet = ch.quiet, depth = st.depth + 1)
		return res, !res && (!em || ch.fatal != .None)
	})
}
