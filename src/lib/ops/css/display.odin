package css

import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// `pup`-style trailing display function parsing for CSS expressions:
//   - `<selector>`            -> `.Default` (matched element nodes)
//   - `<selector> json{}`     -> `.Json`    (`pup`-compatible JSON object per match)
//   - `<selector> text{}`     -> `.Text`    (element string content per match)
//   - `<selector> attr{name}` -> `.Attr`    (named attribute value per match, skipping absent)
//   - `<selector> html{}`     -> `.Html`    (serialized element markup per match)

Display_Kind :: enum u8 {
	Default,
	Json,
	Text,
	Attr,
	Html,
}

Display_Spec :: struct {
	kind: Display_Kind,
	attr: string, // borrowed slice of the input expression when `kind == .Attr`
}

@(private = "file")
trim_markup_ws :: proc "contextless" (s: string) -> (trimmed: string, start_off: int) {
	lo := 0
	for lo < len(s) && kernel.is_markup_ws(s[lo]) {
		lo += 1
	}
	hi := len(s)
	for hi > lo && kernel.is_markup_ws(s[hi - 1]) {
		hi -= 1
	}
	return s[lo:hi], lo
}

// Splits an optional trailing `pup`-style display function (`json{}`, `text{}`, `attr{name}`, `html{}`)
// from `expr`. Returns `(expr, {kind = .Default}, nil)` when no trailing `{...}` suffix is present.
// Zero allocations; returned `selector` and `spec.attr` borrow slices of `expr`.
@(require_results)
split_display :: proc "contextless" (expr: string) -> (selector: string, spec: Display_Spec, err: tape.Error) {
	hi := len(expr)
	for hi > 0 && kernel.is_markup_ws(expr[hi - 1]) {
		hi -= 1
	}
	if hi == 0 || expr[hi - 1] != '}' {
		return expr, {kind = .Default}, nil
	}
	// An odd run of preceding backslashes escapes the trailing `}` (e.g. `.foo\}`, `.w-\{10\}`).
	bs := 0
	for i := hi - 2; i >= 0 && expr[i] == '\\'; i -= 1 {
		bs += 1
	}
	if bs & 1 != 0 {
		return expr, {kind = .Default}, nil
	}

	// Scan backwards from the closing `}` to its matching `{`.
	open := hi - 2
	for open >= 0 && expr[open] != '{' {
		if expr[open] == '}' {
			return "", {}, tape.Fault{at = u64(open), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
		}
		open -= 1
	}
	if open < 0 {
		return "", {}, tape.Fault{at = u64(hi - 1), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
	}

	// Read the display function identifier immediately before `{`.
	fn_end := open
	fn_start := fn_end
	for fn_start > 0 {
		c := expr[fn_start - 1]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-' || c == '_' {
			fn_start -= 1
		} else {
			break
		}
	}
	if fn_start == fn_end {
		return "", {}, tape.Fault{at = u64(open), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
	}
	// Require whitespace separating the CSS selector from the trailing display function.
	if fn_start == 0 || !kernel.is_markup_ws(expr[fn_start - 1]) {
		return "", {}, tape.Fault{at = u64(fn_start), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
	}

	sel_hi := fn_start
	for sel_hi > 0 && kernel.is_markup_ws(expr[sel_hi - 1]) {
		sel_hi -= 1
	}
	if sel_hi == 0 {
		return "", {}, tape.Fault{at = u64(fn_start), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
	}

	fn_name := expr[fn_start:fn_end]
	arg_raw := expr[open + 1 : hi - 1]
	arg, arg_off := trim_markup_ws(arg_raw)

	switch {
	case fold_equal(fn_name, "json"):
		if len(arg) != 0 {
			return "", {}, tape.Fault{at = u64(open + 1 + arg_off), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
		}
		return expr[:sel_hi], {kind = .Json}, nil
	case fold_equal(fn_name, "text"):
		if len(arg) != 0 {
			return "", {}, tape.Fault{at = u64(open + 1 + arg_off), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
		}
		return expr[:sel_hi], {kind = .Text}, nil
	case fold_equal(fn_name, "html"):
		if len(arg) != 0 {
			return "", {}, tape.Fault{at = u64(open + 1 + arg_off), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
		}
		return expr[:sel_hi], {kind = .Html}, nil
	case fold_equal(fn_name, "attr"):
		if len(arg) == 0 {
			return "", {}, tape.Fault{at = u64(open + 1), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
		}
		for i in 0 ..< len(arg) {
			c := arg[i]
			if kernel.is_markup_ws(c) || c == '{' || c == '}' {
				return "", {}, tape.Fault{at = u64(open + 1 + arg_off + i), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
			}
		}
		return expr[:sel_hi], {kind = .Attr, attr = arg}, nil
	}

	return "", {}, tape.Fault{at = u64(fn_start), rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Syntax)}
}

// ---- Streaming CSS selector subset inspection and stack-based matching (`html.Rewriter`)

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
// `:last-child`, `:last-of-type`, `:nth-last-child`, `:nth-last-of-type`, `:only-*`, or `:nth-child(of S)`).
@(require_results)
is_streamable :: proc "contextless" (sel: ^Selector) -> bool {
	if sel == nil {
		return false
	}
	for t in sel.tests {
		#partial switch t.kind {
		case .Has, .Empty:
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

@(private = "file")
STREAM_MATCH_MAX_STEPS :: 65536

// Matches a streamable `Selector` against the top element of `stack` (`stack[len(stack) - 1]`).
@(require_results)
match_stream :: proc "contextless" (sel: ^Selector, stack: []Stream_Element, fold := true) -> bool {
	if sel == nil || len(stack) == 0 {
		return false
	}
	steps := STREAM_MATCH_MAX_STEPS
	return stream_match_list(sel, sel.list, stack, len(stack) - 1, -1, fold, 0, &steps)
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
	fold: bool,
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
		is_root = idx == 0
	} else {
		sb := &stack[idx].prev_siblings[sib_idx]
		tag, attrs, elem_index, elem_of_type = sb.tag, sb.attrs, sb.index, sb.of_type
		is_root = idx == 0
	}

	tests := sel.tests[comp.tests.lo : comp.tests.lo + comp.tests.n]
	for t in tests {
		switch t.kind {
		case .Type, .Type_Ns:
			ns_flags := t.flags & {.Ns_Any, .Ns_None, .Ns_Prefix}
			if ns_flags == {} {
				if !names_equal(fold, tag, stream_text(sel, t.payload.named.name)) {
					return false
				}
			} else {
				epfx, elocal := split_qname(tag)
				if t.payload.named.name.n > 0 && !names_equal(fold, elocal, stream_text(sel, t.payload.named.name)) {
					return false
				}
				if .Ns_None in ns_flags && len(epfx) > 0 {
					return false
				}
				if .Ns_Prefix in ns_flags && (len(epfx) == 0 || epfx != stream_text(sel, t.list)) {
					return false
				}
			}
		case .Attribute, .Attribute_Ns:
			want_name := stream_text(sel, t.payload.match.name)
			want_val := stream_text(sel, t.payload.match.value)
			ns_flags := t.flags & {.Ns_Any, .Ns_None, .Ns_Prefix}
			hit := false
			for a in attrs {
				name_ok := false
				if ns_flags == {} {
					name_ok = names_equal(fold, a.name, want_name)
				} else {
					apfx, alocal := split_qname(a.name)
					if names_equal(fold, alocal, want_name) {
						if .Ns_Any in ns_flags {
							name_ok = true
						} else if .Ns_None in ns_flags {
							name_ok = len(apfx) == 0
						} else {
							name_ok = len(apfx) > 0 && apfx == stream_text(sel, t.list)
						}
					}
				}
				if name_ok {
					fold_val := .Fold in t.flags || (fold && .Sensitive not_in t.flags && .Html_Ci_Attr in t.flags && (.Ns_Any not_in t.flags || len(a.name) == len(want_name)))
					if value_matches(t, a.value, want_val, fold_val) {
						hit = true
						break
					}
					if ns_flags & {.Ns_Any, .Ns_Prefix} == {} {
						break
					}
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
			if depth >= MAX_NESTING || !stream_match_list(sel, t.list, stack, idx, sib_idx, fold, depth + 1, steps) {
				return false
			}
		case .Not:
			if depth >= MAX_NESTING || stream_match_list(sel, t.list, stack, idx, sib_idx, fold, depth + 1, steps) || steps^ <= 0 {
				return false
			}
		case .Has, .Empty:
			return false
		}
	}
	return true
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
	fold: bool,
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
		if !stream_match_compound(sel, comps[j - 1], stack, idx - 1, -1, fold, depth, steps) {
			return false
		}
		return j - 1 == 0 || stream_match_left(sel, comps, j - 1, stack, idx - 1, -1, fold, depth, steps)
	case .Descendant:
		// If `comps[j - 1]` also uses `.Descendant` (or ends the selector), its first matching ancestor
		// strictly dominates all shallower ancestors, preventing exponential backtracking on chains.
		greedy := j - 1 == 0 || comps[j - 1].combinator == .Descendant
		for anc := idx - 1; anc >= 0; anc -= 1 {
			if !stream_take_step(steps) {
				return false
			}
			if !stream_match_compound(sel, comps[j - 1], stack, anc, -1, fold, depth, steps) {
				continue
			}
			if j - 1 == 0 || stream_match_left(sel, comps, j - 1, stack, anc, -1, fold, depth, steps) {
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
		if !stream_match_compound(sel, comps[j - 1], stack, idx, prev_pos, fold, depth, steps) {
			return false
		}
		return j - 1 == 0 || stream_match_left(sel, comps, j - 1, stack, idx, prev_pos, fold, depth, steps)
	case .Subsequent:
		prevs := stack[idx].prev_siblings
		start := (len(prevs) - 1) if sib_idx < 0 else (sib_idx - 1)
		// All siblings share parent `idx`; only `.Next` depends on the exact sibling position.
		greedy := j - 1 == 0 || comps[j - 1].combinator != .Next
		for sp := start; sp >= 0; sp -= 1 {
			if !stream_take_step(steps) {
				return false
			}
			if !stream_match_compound(sel, comps[j - 1], stack, idx, sp, fold, depth, steps) {
				continue
			}
			if j - 1 == 0 || stream_match_left(sel, comps, j - 1, stack, idx, sp, fold, depth, steps) {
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
	fold: bool,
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
		if stream_match_compound(sel, comps[last], stack, idx, sib_idx, fold, depth, steps) &&
		   (last == 0 || stream_match_left(sel, comps, last, stack, idx, sib_idx, fold, depth, steps)) {
			return true
		}
	}
	return false
}
