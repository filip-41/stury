package css

import "stury:lib/base/spell"

// Streaming CSS selector subset inspection and stack-based matching (`html.Rewriter`).

Stream_Attr :: struct {
	name:  string,
	value: string,
}

Stream_Sibling :: struct {
	tag:     string,
	attrs:   []Stream_Attr,
	index:   u32, // 1-based child element index
	of_type: u32, // 1-based index among same-tag siblings
}

Stream_Element :: struct {
	tag:           string,
	attrs:         []Stream_Attr,
	index:         u32,              // 1-based child element index in parent
	of_type:       u32,              // 1-based index among same-tag siblings in parent
	prev_siblings: []Stream_Sibling, // preceding element siblings (oldest -> newest)
}

// Returns true iff `sel` uses only the single-pass streaming CSS subset (no `:has`, `:empty`,
// namespace selectors `|t`/`p|t`/`*|t`/`[|a]`/`[p|a]`/`[*|a]`, `:last-child`, `:last-of-type`,
// `:nth-last-child`, `:nth-last-of-type`, `:only-*`, or `:nth-child(of S)`).
// Note: `:root` cannot detect whether a later top-level sibling follows in a single pass.
@(require_results)
is_streamable :: proc "contextless" (sel: ^Selector) -> bool {
	if sel == nil {
		return false
	}
	for t in sel.tests {
		#partial switch t.kind {
		case .Has, .Empty, .Type_Ns, .Attribute_Ns, .Contains:
			return false
		case .Nth:
			if .Last in t.flags || t.list.n > 0 {
				return false
			}
		}
	}
	return true
}

// Returns true iff `sel` contains any `+` (`.Next`) or `~` (`.Subsequent`) sibling combinator.
@(require_results)
uses_sibling_combinator :: proc "contextless" (sel: ^Selector) -> bool {
	if sel == nil {
		return false
	}
	for c in sel.compounds {
		if c.combinator == .Next || c.combinator == .Subsequent {
			return true
		}
	}
	return false
}

// Per-handler step cap. `match_stream` fails closed (returns `false` with no error to `html.Rewriter`) on exhaustion.
@(private = "file")
STREAM_MATCH_MAX_STEPS :: 65536

// Matches a streamable `Selector` against the top element of `stack` (`stack[len(stack) - 1]`).
// Names compare ASCII case-insensitively. Fails closed (`false`) on step exhaustion; `:root` cannot detect
// following top-level siblings in a single pass.
@(require_results)
match_stream :: proc "contextless" (sel: ^Selector, stack: []Stream_Element) -> bool {
	if sel == nil || len(stack) == 0 {
		return false
	}
	steps := STREAM_MATCH_MAX_STEPS
	return stream_match_list(sel, sel.list, stack, len(stack) - 1, -1, 0, &steps)
}

@(private = "file")
stream_take_step :: #force_inline proc "contextless" (steps: ^int) -> bool {
	if steps^ <= 0 {
		return false
	}
	steps^ -= 1
	return true
}

@(private = "file")
stream_text :: #force_inline proc "contextless" (sel: ^Selector, r: Run) -> string {
	return string(sel.text[r.lo : r.lo + r.n])
}

// Evaluates a compound selector against either `stack[idx]` (when `sib_idx < 0`) or
// `stack[idx].prev_siblings[sib_idx]` (when `sib_idx >= 0`).
@(private = "file")
stream_match_compound :: proc "contextless" (
	sel: ^Selector,
	comp: Compound,
	stack: []Stream_Element,
	idx: int,
	sib_idx: int,
	depth: int,
	steps: ^int,
) -> bool {
	tag: string
	attrs: []Stream_Attr
	elem_index: u32
	elem_of_type: u32
	is_root := false

	if sib_idx < 0 {
		el := &stack[idx]
		tag, attrs, elem_index, elem_of_type = el.tag, el.attrs, el.index, el.of_type
		is_root = idx == 0 && elem_index == 1 && len(stack[0].prev_siblings) == 0
	} else {
		sb := &stack[idx].prev_siblings[sib_idx]
		tag, attrs, elem_index, elem_of_type = sb.tag, sb.attrs, sb.index, sb.of_type
	}

	tests := sel.tests[comp.tests.lo : comp.tests.lo + comp.tests.n]
	for t in tests {
		switch t.kind {
		case .Type:
			if !spell.ascii_eq_fold(tag, stream_text(sel, t.payload.named.name)) {
				return false
			}
		case .Attribute:
			want_name := stream_text(sel, t.payload.match.name)
			want_val := stream_text(sel, t.payload.match.value)
			hit := false
			for a in attrs {
				if spell.ascii_eq_fold(a.name, want_name) {
					fold_val := .Fold in t.flags || .Html_Ci_Attr in t.flags
					if value_matches(t, a.value, want_val, fold_val) {
						hit = true
					}
					break
				}
			}
			if !hit {
				return false
			}
		case .Root:
			if !is_root {
				return false
			}
		case .Nth:
			pos := elem_of_type if .Of_Type in t.flags else elem_index
			if !nth(t.payload.nth.a, t.payload.nth.b, i64(pos)) {
				return false
			}
		case .Is:
			if depth >= MAX_NESTING || !stream_match_list(sel, t.list, stack, idx, sib_idx, depth + 1, steps) {
				return false
			}
		case .Not:
			if depth >= MAX_NESTING || stream_match_list(sel, t.list, stack, idx, sib_idx, depth + 1, steps) || steps^ <= 0 {
				return false
			}
		case .Checked:
			if !stream_match_checked(tag, attrs) {
				return false
			}
		case .Disabled:
			if !stream_match_disabled(stack, idx, sib_idx, tag, attrs) {
				return false
			}
		case .Has, .Empty, .Type_Ns, .Attribute_Ns, .Contains:
			return false
		}
	}
	return true
}

@(private = "file")
stream_has_attr :: #force_inline proc "contextless" (attrs: []Stream_Attr, want: string) -> bool {
	for a in attrs {
		if spell.ascii_eq_fold(a.name, want) {
			return true
		}
	}
	return false
}

@(private = "file")
stream_attr_eq_fold :: #force_inline proc "contextless" (attrs: []Stream_Attr, name, want: string) -> bool {
	for a in attrs {
		if spell.ascii_eq_fold(a.name, name) {
			return spell.ascii_eq_fold(a.value, want)
		}
	}
	return false
}

@(private = "file")
stream_match_checked :: proc "contextless" (tag: string, attrs: []Stream_Attr) -> bool {
	if spell.ascii_eq_fold(tag, "input") {
		return stream_has_attr(attrs, "checked") && (stream_attr_eq_fold(attrs, "type", "checkbox") || stream_attr_eq_fold(attrs, "type", "radio"))
	}
	if spell.ascii_eq_fold(tag, "option") {
		return stream_has_attr(attrs, "selected")
	}
	return false
}

@(private = "file")
stream_is_first_legend :: proc "contextless" (child_tag: string, prev_sibs: []Stream_Sibling) -> bool {
	if !spell.ascii_eq_fold(child_tag, "legend") {
		return false
	}
	for sb in prev_sibs {
		if spell.ascii_eq_fold(sb.tag, "legend") {
			return false
		}
	}
	return true
}

@(private = "file")
stream_match_disabled :: proc "contextless" (stack: []Stream_Element, idx: int, sib_idx: int, tag: string, attrs: []Stream_Attr) -> bool {
	if !is_disableable_tag(tag, true) {
		return false
	}
	if stream_has_attr(attrs, "disabled") {
		return true
	}
	if spell.ascii_eq_fold(tag, "option") {
		if idx > 0 && spell.ascii_eq_fold(stack[idx - 1].tag, "optgroup") && stream_has_attr(stack[idx - 1].attrs, "disabled") {
			return true
		}
		return false
	}
	if !is_fieldset_disabled_target(tag, true) {
		return false
	}
	// If testing a previous sibling (`sib_idx >= 0`), its parent is `stack[idx - 1]` and its own
	// preceding siblings are `stack[idx].prev_siblings[:sib_idx]`.
	child_tag := tag
	child_prevs := stack[idx].prev_siblings if sib_idx < 0 else stack[idx].prev_siblings[:sib_idx]
	for anc := idx - 1; anc >= 0; anc -= 1 {
		ael := &stack[anc]
		if spell.ascii_eq_fold(ael.tag, "fieldset") && stream_has_attr(ael.attrs, "disabled") {
			if !stream_is_first_legend(child_tag, child_prevs) {
				return true
			}
		}
		child_tag = ael.tag
		child_prevs = ael.prev_siblings
	}
	return false
}

// Matches `comps[0..<j]` given that `comps[j]` already matched `(idx, sib_idx)`.
@(private = "file")
stream_match_left :: proc "contextless" (
	sel: ^Selector,
	comps: []Compound,
	j: int,
	stack: []Stream_Element,
	idx: int,
	sib_idx: int,
	depth: int,
	steps: ^int,
) -> bool {
	if j <= 0 {
		return true
	}
	if !stream_take_step(steps) {
		return false
	}
	comb := comps[j].combinator
	switch comb {
	case .Child:
		if idx <= 0 {
			return false
		}
		if !stream_match_compound(sel, comps[j - 1], stack, idx - 1, -1, depth, steps) {
			return false
		}
		return j - 1 == 0 || stream_match_left(sel, comps, j - 1, stack, idx - 1, -1, depth, steps)
	case .Descendant:
		// If `comps[j - 1]` also uses `.Descendant` (or ends the selector), its first matching ancestor
		// strictly dominates all shallower ancestors, preventing exponential backtracking on chains.
		greedy := j - 1 == 0 || comps[j - 1].combinator == .Descendant
		for anc := idx - 1; anc >= 0; anc -= 1 {
			if !stream_take_step(steps) {
				return false
			}
			if !stream_match_compound(sel, comps[j - 1], stack, anc, -1, depth, steps) {
				continue
			}
			if j - 1 == 0 || stream_match_left(sel, comps, j - 1, stack, anc, -1, depth, steps) {
				return true
			}
			if greedy {
				return false
			}
		}
		return false
	case .Next:
		prevs := stack[idx].prev_siblings
		prev_pos := (len(prevs) - 1) if sib_idx < 0 else (sib_idx - 1)
		if prev_pos < 0 {
			return false
		}
		if !stream_match_compound(sel, comps[j - 1], stack, idx, prev_pos, depth, steps) {
			return false
		}
		return j - 1 == 0 || stream_match_left(sel, comps, j - 1, stack, idx, prev_pos, depth, steps)
	case .Subsequent:
		prevs := stack[idx].prev_siblings
		start := (len(prevs) - 1) if sib_idx < 0 else (sib_idx - 1)
		// All siblings share parent `idx`; only `.Next` depends on the exact sibling position.
		greedy := j - 1 == 0 || comps[j - 1].combinator != .Next
		for sp := start; sp >= 0; sp -= 1 {
			if !stream_take_step(steps) {
				return false
			}
			if !stream_match_compound(sel, comps[j - 1], stack, idx, sp, depth, steps) {
				continue
			}
			if j - 1 == 0 || stream_match_left(sel, comps, j - 1, stack, idx, sp, depth, steps) {
				return true
			}
			if greedy {
				return false
			}
		}
		return false
	}
	return false
}

@(private = "file")
stream_match_list :: proc "contextless" (
	sel: ^Selector,
	list: Run,
	stack: []Stream_Element,
	idx: int,
	sib_idx: int,
	depth: int,
	steps: ^int,
) -> bool {
	complexes := sel.complexes[list.lo : list.lo + list.n]
	for cx in complexes {
		if cx.compounds.n == 0 {
			continue
		}
		if !stream_take_step(steps) {
			return false
		}
		comps := sel.compounds[cx.compounds.lo : cx.compounds.lo + cx.compounds.n]
		last := len(comps) - 1
		if stream_match_compound(sel, comps[last], stack, idx, sib_idx, depth, steps) &&
		   (last == 0 || stream_match_left(sel, comps, last, stack, idx, sib_idx, depth, steps)) {
			return true
		}
	}
	return false
}
