package engine

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// Schema branch expansion, Damerau-Levenshtein typo suggestions, and error formatting.

@(private = "file")
EDIT_DIST_MAX_LEN :: 96

// Expands `ids`, keeps satisfiable branches, and appends into `out` up to `fc.max_branches`.
// Returns `(added_any, became_open)`.
@(private)
filter_expand_into :: proc(fc: ^Filter_Checker, ids: []rules.Node_Index, out: ^[dynamic]Filter_Branch) -> (added_any, is_open: bool) {
	if len(ids) == 0 { return true, true }
	sub, complete := filter_expand_nodes(fc, ids)
	if !complete {
		fc.truncated = true
		return true, true
	}
	for sb in sub {
		if filter_branch_kinds(fc.desc, sb) == {} { continue }
		added_any = true
		if len(out^) >= fc.max_branches {
			fc.truncated = true
			return true, true
		}
		append(out, sb)
	}
	return added_any, false
}

// Resolves non-negative array index `idx` across conjunction `br`, appending child nodes to `child_ids`.
@(private)
filter_resolve_branch_index :: proc(d: ^rules.Description, br: Filter_Branch, idx: int, child_ids: ^[dynamic]rules.Node_Index) -> (oob: bool, oob_len: int) {
	oob_len = -1
	evaluated := false
	for id in br {
		n := &d.nodes[id]
		if mi, has_mi := n.rules.max_items.?; has_mi && u64(idx) >= mi {
			return true, int(min(mi, u64(max(int))))
		}
		if n.array < 0 { continue }
		arr := &d.arrays[n.array]
		if idx < len(arr.prefix) {
			evaluated = true
			if pnode := arr.prefix[idx]; pnode != rules.NONE {
				if is_false_node(d, pnode) { return true, idx }
				append_unique_node(child_ids, pnode)
			}
		} else if arr.items != rules.NONE {
			evaluated = true
			if is_false_node(d, arr.items) { return true, len(arr.prefix) }
			append_unique_node(child_ids, arr.items)
		}
	}
	if !evaluated {
		for id in br {
			if ui, has_ui := d.nodes[id].unevaluated_items.?; has_ui && ui != rules.NONE {
				if is_false_node(d, ui) { return true, filter_max_prefix_len_in_branch(d, br) }
				append_unique_node(child_ids, ui)
			}
		}
	}
	return false, -1
}

@(private)
filter_unwrap_array_state :: proc(fc: ^Filter_Checker, st: Filter_State) -> Filter_State {
	if st.kind != .Branches { return {kind = .Any} }
	next_branches := make([dynamic]Filter_Branch, 0, 8, fc.scratch)
	any_open := false
	for br in st.branches {
		if .Array not_in filter_branch_kinds(fc.desc, br) { continue }
		elem_open, _ := filter_collect_branch_array_elements(fc, br, &next_branches)
		any_open ||= elem_open
	}
	return {kind = .Any} if (any_open || len(next_branches) == 0) else {kind = .Branches, branches = next_branches[:]}
}

@(private)
filter_collect_branch_array_elements :: proc(fc: ^Filter_Checker, br: Filter_Branch, out: ^[dynamic]Filter_Branch) -> (is_open, added_any: bool) {
	d := fc.desc
	max_pref := filter_max_prefix_len_in_branch(d, br)
	ids := make([dynamic]rules.Node_Index, 0, 4, fc.scratch)

	// Prefix positions 0 ..< max_pref plus one representative tail position `max_pref`.
	for i in 0 ..= max_pref {
		clear(&ids)
		if oob, _ := filter_resolve_branch_index(d, br, i, &ids); oob { continue }
		added, opened := filter_expand_into(fc, ids[:], out)
		if opened { return true, true }
		added_any ||= added
	}
	return false, added_any
}

@(private)
filter_collect_branch_object_values :: proc(fc: ^Filter_Checker, br: Filter_Branch, out: ^[dynamic]Filter_Branch) -> (is_open: bool) {
	d := fc.desc
	any_closed, has_add_schema, has_dep_schema := false, false, false
	add_ids := make([dynamic]rules.Node_Index, 0, 4, fc.scratch)
	member_names := make([dynamic]string, 0, 8, fc.scratch)

	for id in br {
		n := &d.nodes[id]
		if n.object < 0 { continue }
		o := &d.objects[n.object]
		for dep in o.dependents { if dep.node != nil { has_dep_schema = true; break } }
		for m in o.members {
			if !m.only_required && !slice.contains(member_names[:], m.name) { append(&member_names, m.name) }
		}
		for pat in o.patterns {
			if pat.node == rules.NONE { return true }
			_, opened := filter_expand_into(fc, []rules.Node_Index{pat.node}, out)
			if opened { return true }
		}
		if o.additional != rules.NONE {
			if is_false_node(d, o.additional) { any_closed = true } else { has_add_schema = true; append_unique_node(&add_ids, o.additional) }
		}
	}
	if !any_closed && !has_add_schema && !has_dep_schema {
		for id in br {
			if u, has_u := d.nodes[id].unevaluated_properties.?; has_u && u != rules.NONE {
				if is_false_node(d, u) { any_closed = true } else { has_add_schema = true; append_unique_node(&add_ids, u) }
			}
		}
	}

	child_ids := make([dynamic]rules.Node_Index, 0, 4, fc.scratch)
	for name in member_names {
		clear(&child_ids)
		if resolve_branch_member(d, br, name, &fc.regex_cache, &child_ids, fail_open = true, strict_dependents = true) { continue }
		if _, opened := filter_expand_into(fc, child_ids[:], out); opened { return true }
	}
	if !any_closed {
		if !has_add_schema { return true }
		if _, opened := filter_expand_into(fc, add_ids[:], out); opened { return true }
	}
	return false
}

// ---- Schema helpers

@(private)
filter_expand_nodes :: proc(fc: ^Filter_Checker, ids: []rules.Node_Index) -> (out: []Filter_Branch, complete: bool) {
	raw, ok := rules.branches(fc.desc, ids, choices = true, limit = fc.max_branches, allocator = fc.scratch, scratch = fc.scratch)
	if !ok { return nil, false }
	res, err := make([]Filter_Branch, len(raw), fc.scratch)
	if err != nil { fc.err = err; return nil, false }
	for b, i in raw { res[i] = b[:] }
	return res, true
}

@(private = "file")
value_kind_mask :: proc "contextless" (v: rules.Value) -> rules.Kinds {
	switch rules.value_kind(v) {
	case .Null:        return {.Null}
	case .False, .True: return {.Bool}
	case .Number:      return {.Integer, .Number}
	case .String:      return {.String}
	case .Bytes:       return {.Bytes}
	case .Array:       return {.Array}
	case .Object:      return {.Object}
	}
	return rules.EVERY_KIND
}

@(private)
filter_branch_kinds :: proc "contextless" (d: ^rules.Description, ids: Filter_Branch) -> rules.Kinds {
	k := rules.EVERY_KIND
	for id in ids {
		if id == rules.NONE || int(id) >= len(d.nodes) { continue }
		n := &d.nodes[id]
		nk := n.kinds + ({.Integer} if .Number in n.kinds else {})
		if cv, has_c := n.const_of.?; has_c { nk &= value_kind_mask(cv) }
		if n.has_enum {
			ek: rules.Kinds
			for ev in n.enum_of { ek |= value_kind_mask(ev) }
			nk &= ek
		}
		k &= nk
		if k == {} { return {} }
	}
	return k
}

@(private)
filter_state_kinds :: proc "contextless" (d: ^rules.Description, st: Filter_State) -> rules.Kinds {
	if st.outer_array || st.kind == .Array_Of_Kinds { return {.Array} }
	switch st.kind {
	case .Any:            return rules.EVERY_KIND
	case .Kinds:          return st.kinds
	case .Array_Of_Kinds: return {.Array}
	case .Branches:
		k: rules.Kinds
		for br in st.branches { k |= filter_branch_kinds(d, br) }
		return k
	}
	return rules.EVERY_KIND
}

@(private)
filter_max_prefix_len_in_branch :: proc "contextless" (d: ^rules.Description, br: Filter_Branch) -> int {
	best := 0
	for id in br {
		if n := &d.nodes[id]; n.array >= 0 { best = max(best, len(d.arrays[n.array].prefix)) }
	}
	return best
}

@(private = "file")
append_unique_node :: proc(dst: ^[dynamic]rules.Node_Index, id: rules.Node_Index) {
	if id != rules.NONE && !slice.contains(dst[:], id) { append(dst, id) }
}

@(private)
filter_collect_branch_member_candidates :: proc(d: ^rules.Description, br: Filter_Branch, exclude: string, out: ^[dynamic]string) {
	for id in br {
		n := &d.nodes[id]
		if n.object < 0 { continue }
		for m in d.objects[n.object].members {
			if m.only_required || m.name == exclude || m.name == "" { continue }
			if m.node != rules.NONE && is_false_node(d, m.node) { continue }
			if !slice.contains(out[:], m.name) { append(out, m.name) }
		}
	}
}

// ---- Typo suggestions (bounded Damerau-Levenshtein)

@(private = "file")
ascii_lower :: #force_inline proc "contextless" (c: u8) -> u8 {
	return c + ('a' - 'A') if (c >= 'A' && c <= 'Z') else c
}

// Bounded Damerau-Levenshtein edit distance (transpositions cost 1); returns `> 96` when either input exceeds 96 bytes.
damerau_levenshtein :: proc "contextless" (a, b: string, fold_case: bool) -> int {
	na, nb := len(a), len(b)
	if na == 0 { return nb }
	if nb == 0 { return na }
	if na > EDIT_DIST_MAX_LEN || nb > EDIT_DIST_MAX_LEN { return EDIT_DIST_MAX_LEN + 1 }
	prev2, prev1, curr: [EDIT_DIST_MAX_LEN + 1]int
	for j in 0 ..= nb { prev1[j] = j }
	for i in 1 ..= na {
		curr[0] = i
		ca := ascii_lower(a[i - 1]) if fold_case else a[i - 1]
		ca_prev := (ascii_lower(a[i - 2]) if fold_case else a[i - 2]) if i > 1 else u8(0)
		for j in 1 ..= nb {
			cb := ascii_lower(b[j - 1]) if fold_case else b[j - 1]
			d := min(prev1[j] + 1, curr[j - 1] + 1, prev1[j - 1] + (0 if ca == cb else 1))
			if i > 1 && j > 1 {
				cb_prev := ascii_lower(b[j - 2]) if fold_case else b[j - 2]
				if ca == cb_prev && ca_prev == cb { d = min(d, prev2[j - 2] + 1) }
			}
			curr[j] = d
		}
		prev2, prev1 = prev1, curr
	}
	return prev1[nb]
}

// Closest candidate to `key` under Damerau-Levenshtein distance, or `""` if none is close.
// When `max_dist <= 0`, uses a length-scaled threshold (1 for <=2, 2 for <=5, up to 3).
did_you_mean :: proc "contextless" (key: string, candidates: []string, max_dist := 0) -> string {
	if len(key) == 0 || len(candidates) == 0 || len(key) > EDIT_DIST_MAX_LEN { return "" }
	lim := max_dist if max_dist > 0 else (1 if len(key) <= 2 else (2 if len(key) <= 5 else min(3, len(key) / 2)))
	best, best_ci, best_cs := "", lim + 1, lim + 2
	for cand in candidates {
		if len(cand) == 0 || len(cand) > EDIT_DIST_MAX_LEN || abs(len(key) - len(cand)) > lim { continue }
		ci := damerau_levenshtein(key, cand, fold_case = true)
		if ci > lim { continue }
		cs := damerau_levenshtein(key, cand, fold_case = false)
		if best == "" || ci < best_ci || (ci == best_ci && (cs < best_cs || (cs == best_cs && cand < best))) {
			best, best_ci, best_cs = cand, ci, cs
		}
	}
	return best
}

// ---- Error formatting and deduplication

// Whether `s` reads back as a bare `.name` identifier: ASCII letter or `_` first, then letters, digits, or `_`.
is_simple_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 { return false }
	for c, i in transmute([]u8)s {
		letter := (c | 0x20 >= 'a' && c | 0x20 <= 'z') || c == '_'
		if !letter && (i == 0 || c - '0' >= 10) { return false }
	}
	return true
}

@(private)
filter_format_step_label :: proc(fc: ^Filter_Checker, step: tape.Step) -> string {
	sb := strings.builder_make(0, 24, fc.scratch)
	switch s in step {
	case tape.Name:
		name := string(s)
		if is_simple_ident(name) { fmt.sbprintf(&sb, ".%s", name) } else { fmt.sbprintf(&sb, "[%q]", name) }
	case tape.Index:
		fmt.sbprintf(&sb, "[%d]", int(s))
	case tape.All:
		strings.write_string(&sb, "[*]" if fc.opts.lang == .Jsonpath else "[]")
	case tape.Slice:
		strings.write_byte(&sb, '[')
		if s.lo != 0 || s.hi == nil { fmt.sbprintf(&sb, "%d", s.lo) }
		strings.write_byte(&sb, ':')
		if hi, ok := s.hi.?; ok { fmt.sbprintf(&sb, "%d", hi) }
		strings.write_byte(&sb, ']')
	case tape.Descend:
		strings.write_string(&sb, "..")
	}
	return strings.to_string(sb)
}

@(private = "file")
format_path :: proc(fc: ^Filter_Checker, steps: []tape.Step) -> string {
	sb := strings.builder_make(0, 48, fc.scratch)
	if fc.opts.lang == .Jsonpath { strings.write_byte(&sb, '$') }
	for step, i in steps {
		switch s in step {
		case tape.Name:
			name := string(s)
			if fc.opts.lang == .Sql && i == 0 {
				if is_simple_ident(name) { strings.write_string(&sb, name) } else { fmt.sbprintf(&sb, "%q", name) }
			} else if is_simple_ident(name) { fmt.sbprintf(&sb, ".%s", name) } else if fc.opts.lang == .Jq && i == 0 { fmt.sbprintf(&sb, ".[%q]", name) } else { fmt.sbprintf(&sb, "[%q]", name) }
		case tape.Index:
			if fc.opts.lang == .Jq && i == 0 { strings.write_byte(&sb, '.') }
			fmt.sbprintf(&sb, "[%d]", int(s))
		case tape.All:
			strings.write_string(&sb, "[*]" if fc.opts.lang == .Jsonpath else (".[]" if i == 0 else "[]"))
		case tape.Slice:
			if fc.opts.lang == .Jq && i == 0 { strings.write_byte(&sb, '.') }
			strings.write_string(&sb, filter_format_step_label(fc, s))
		case tape.Descend:
			strings.write_string(&sb, "..")
		}
	}
	if strings.builder_len(sb) == 0 { strings.write_byte(&sb, '.') }
	return strings.to_string(sb)
}

@(private)
filter_format_kinds :: proc(fc: ^Filter_Checker, kinds: rules.Kinds) -> string {
	if kinds == {} { return "never" }
	names: [8]string
	n := 0
	if .Null in kinds { names[n] = "null"; n += 1 }
	if .Bool in kinds { names[n] = "boolean"; n += 1 }
	if .Number in kinds { names[n] = "number"; n += 1 } else if .Integer in kinds { names[n] = "integer"; n += 1 }
	if .String in kinds { names[n] = "string"; n += 1 }
	if .Bytes in kinds { names[n] = "bytes"; n += 1 }
	if .Array in kinds { names[n] = "array"; n += 1 }
	if .Object in kinds { names[n] = "object"; n += 1 }
	if n == 1 { return names[0] }
	sb := strings.builder_make(0, 32, fc.scratch)
	for i in 0 ..< n {
		if i > 0 { strings.write_string(&sb, " or " if i == n - 1 else ", ") }
		strings.write_string(&sb, names[i])
	}
	return strings.to_string(sb)
}

@(private = "file")
push_error :: proc(fc: ^Filter_Checker, e: Filter_Error) {
	if fc.err != nil { return }
	if len(fc.errors) >= fc.max_errors { fc.truncated = true; return }
	for prev in fc.errors {
		if prev.kind == e.kind && prev.path == e.path && prev.step == e.step { return }
	}
	a := fc.out_alloc
	cloned := Filter_Error{kind = e.kind, tuple_len = e.tuple_len, index = e.index}
	e1, e2, e3, e4, e5: runtime.Allocator_Error
	cloned.path, e1 = strings.clone(e.path, a)
	cloned.step, e2 = strings.clone(e.step, a)
	cloned.expected, e3 = strings.clone(e.expected, a)
	cloned.actual, e4 = strings.clone(e.actual, a)
	cloned.suggestion, e5 = strings.clone(e.suggestion, a)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || e5 != nil {
		delete(cloned.path, a); delete(cloned.step, a); delete(cloned.expected, a); delete(cloned.actual, a); delete(cloned.suggestion, a)
		fc.err = .Out_Of_Memory
		return
	}
	if _, aerr := append(&fc.errors, cloned); aerr != nil {
		delete(cloned.path, a); delete(cloned.step, a); delete(cloned.expected, a); delete(cloned.actual, a); delete(cloned.suggestion, a)
		fc.err = aerr
	}
}

@(private)
filter_emit_unknown_member :: proc(fc: ^Filter_Checker, prefix: []tape.Step, key, suggestion: string) {
	push_error(fc, {kind = .Unknown_Member, path = format_path(fc, prefix), step = key, suggestion = suggestion})
}

@(private)
filter_emit_wrong_type :: proc(fc: ^Filter_Checker, prefix: []tape.Step, step_label, expected, actual: string) {
	push_error(fc, {kind = .Wrong_Type, path = format_path(fc, prefix), step = step_label, expected = expected, actual = actual})
}

@(private)
filter_emit_oob :: proc(fc: ^Filter_Checker, prefix: []tape.Step, idx, tuple_len: int) {
	push_error(fc, {kind = .Index_Out_Of_Bounds, path = format_path(fc, prefix), step = filter_format_step_label(fc, tape.Index(idx)), tuple_len = tuple_len, index = idx})
}
