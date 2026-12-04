package engine

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/rules"

// Sound-first static filter-against-schema checker shared by `jq` and RFC 9535 `jsonpath`,
// over both JSON Schema and SQL DDL (`rules.Description`).
// Zero `core:os`, zero `context.temp_allocator`, zero global mutable state, WASM-clean.

Filter_Lang :: enum u8 {
	Jq,
	Jsonpath,
}

Filter_Check_Options :: struct {
	lang:         Filter_Lang,
	null_input:   bool, // -n: root is .Null
	raw_input:    bool, // -R: root is .String
	slurp:        bool, // -s: wraps root as array (unless null_input or raw_input)
	cells:        bool, // --from csv/tsv/plain: unwraps root table array to single row record
	no_header:    bool, // --no-header (with cells): each row is an array of cells
	infer:        bool, // --infer (with cells): cells may be typed scalars rather than always string
	max_steps:    int,  // analysis step budget (0 => DEFAULT_FILTER_CHECK_STEPS)
	max_branches: int,  // max expanded schema branches per state (0 => DEFAULT_FILTER_CHECK_BRANCHES)
	max_errors:   int,  // cap on reported errors (0 => DEFAULT_FILTER_CHECK_MAX_ERRORS)
}

Filter_Error_Kind :: enum u8 {
	Unknown_Member,
	Wrong_Type,
	Index_Out_Of_Bounds,
}

Filter_Error :: struct {
	kind:       Filter_Error_Kind,
	path:       string,
	step:       string,
	expected:   string,
	actual:     string,
	suggestion: string,
	tuple_len:  int,
	index:      int,
}

Filter_Check_Result :: struct {
	valid:     bool,
	errors:    []Filter_Error,
	truncated: bool,
	allocator: runtime.Allocator,
}

@(private = "file") DEFAULT_FILTER_CHECK_STEPS :: 16384
@(private = "file") DEFAULT_FILTER_CHECK_BRANCHES :: 128
@(private = "file") DEFAULT_FILTER_CHECK_MAX_ERRORS :: 256
@(private = "file") REGEX_STEP_LIMIT :: 10_000
@(private = "file") EDIT_DIST_MAX_LEN :: 64

filter_check_result_destroy :: proc(res: ^Filter_Check_Result) {
	if res == nil { return }
	a := res.allocator
	for e in res.errors {
		delete(e.path, a)
		delete(e.step, a)
		delete(e.expected, a)
		delete(e.actual, a)
		delete(e.suggestion, a)
	}
	delete(res.errors, a)
	res^ = {}
}

// Formats a human-readable diagnostic message for `e`, owned by `allocator`.
@(require_results)
check_filter_error_message :: proc(e: Filter_Error, allocator := context.allocator) -> (msg: string, err: runtime.Allocator_Error) {
	sb := strings.builder_make(0, 96, allocator) or_return
	ok := false
	defer if !ok { strings.builder_destroy(&sb) }
	switch e.kind {
	case .Unknown_Member:
		fmt.sbprintf(&sb, "unknown property %q at %s", e.step, e.path)
		if e.suggestion != "" {
			fmt.sbprintf(&sb, "; did you mean %q?", e.suggestion)
		} else {
			strings.write_string(&sb, " (not allowed by closed object schema)")
		}
	case .Wrong_Type:
		fmt.sbprintf(&sb, "cannot apply %s to %s at %s (expected %s)", e.step, e.actual, e.path, e.expected)
	case .Index_Out_Of_Bounds:
		fmt.sbprintf(&sb, "index [%d] out of bounds at %s (tuple has %d %s)", e.index, e.path, e.tuple_len, "item" if e.tuple_len == 1 else "items")
	}
	ok = true
	return strings.to_string(sb), nil
}

@(private = "file") State_Kind :: enum u8 { Any, Kinds, Array_Of_Kinds, Branches }
@(private = "file") Branch :: []rules.Node_Index
@(private = "file") Regex_Entry :: struct { valid: bool, re: regex.Regex }

@(private = "file")
State :: struct {
	kind:        State_Kind,
	kinds:       rules.Kinds,
	branches:    []Branch,
	outer_array: bool, // `-s` synthetic array wrapper around this state
	csv_row:     bool, // at a CSV/TSV row without `--infer`: stepping into a cell yields `.String`
}

@(private = "file")
Filter_Checker :: struct {
	desc:         ^rules.Description,
	opts:         Filter_Check_Options,
	max_steps:    int,
	max_branches: int,
	max_errors:   int,
	steps_used:   int,
	truncated:    bool,
	out_alloc:    runtime.Allocator,
	scratch:      runtime.Allocator,
	regex_cache:  map[string]Regex_Entry,
	re_scratch:   regex.Scratch,
	has_re_sc:    bool,
	errors:       [dynamic]Filter_Error,
	err:          runtime.Allocator_Error,
}

// Validates extracted query access `paths` against compiled schema `desc` under `opts`.
// Refuses a step only when no reachable schema branch can accept it (sound-first, zero false positives).
@(require_results)
check_filter_paths :: proc(
	paths: []query.Demand_Path,
	desc: ^rules.Description,
	opts := Filter_Check_Options{},
	allocator := context.allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	res.allocator = allocator
	if len(paths) == 0 {
		res.valid = true
		return res, nil
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)

	fc := Filter_Checker {
		desc         = desc,
		opts         = opts,
		max_steps    = opts.max_steps if opts.max_steps > 0 else DEFAULT_FILTER_CHECK_STEPS,
		max_branches = opts.max_branches if opts.max_branches > 0 else DEFAULT_FILTER_CHECK_BRANCHES,
		max_errors   = opts.max_errors if opts.max_errors > 0 else DEFAULT_FILTER_CHECK_MAX_ERRORS,
		out_alloc    = allocator,
		scratch      = scratch,
		regex_cache  = make(map[string]Regex_Entry, 8, scratch) or_return,
		errors       = make([dynamic]Filter_Error, 0, 4, allocator) or_return,
	}
	ok := false
	defer {
		if fc.has_re_sc { regex.scratch_destroy(&fc.re_scratch) }
		if !ok {
			tmp := Filter_Check_Result{errors = fc.errors[:], allocator = allocator}
			filter_check_result_destroy(&tmp)
		}
	}

	root_state := build_root_state(&fc)
	if fc.err != nil { return {}, fc.err }

	for p in paths {
		if len(fc.errors) >= fc.max_errors || fc.steps_used >= fc.max_steps {
			fc.truncated = true
			break
		}
		check_one_path(&fc, root_state, p.steps, p.attr)
		if fc.err != nil { return {}, fc.err }
	}

	ok = true
	res.errors, res.valid, res.truncated = fc.errors[:], len(fc.errors) == 0, fc.truncated
	return res, nil
}

@(private = "file")
inferred_cell_kinds :: #force_inline proc "contextless" (infer: bool) -> rules.Kinds {
	return {.Null, .Bool, .Integer, .Number, .String} if infer else {.String}
}

@(private = "file")
build_root_state :: proc(fc: ^Filter_Checker) -> State {
	opts := fc.opts
	if opts.null_input { return {kind = .Kinds, kinds = {.Null}} }
	if opts.raw_input { return {kind = .Kinds, kinds = {.String}} }
	if fc.desc == nil || fc.desc.root == rules.NONE || int(fc.desc.root) >= len(fc.desc.nodes) {
		if opts.cells && opts.no_header {
			return {kind = .Array_Of_Kinds, kinds = inferred_cell_kinds(opts.infer), outer_array = opts.slurp, csv_row = !opts.infer}
		}
		return {kind = .Any}
	}

	root_ids := [1]rules.Node_Index{fc.desc.root}
	brs, complete := expand_nodes(fc, root_ids[:])
	if !complete { fc.truncated = true; return {kind = .Any} }
	st := State{kind = .Branches, branches = brs}

	if opts.cells {
		rk := state_kinds(fc.desc, st)
		if opts.no_header {
			if .Array in rk && .Object not_in rk {
				elem := unwrap_array_state(fc, st)
				ek := state_kinds(fc.desc, elem)
				if elem.kind == .Any || (.Object in ek && .Array not_in ek) {
					st = {kind = .Array_Of_Kinds, kinds = inferred_cell_kinds(opts.infer)}
				} else if .Array in ek {
					st = elem
				}
			} else {
				st = {kind = .Array_Of_Kinds, kinds = inferred_cell_kinds(opts.infer)}
			}
		} else if .Array in rk && .Object not_in rk {
			st = unwrap_array_state(fc, st)
		}
		st.csv_row = !opts.infer
	}
	if opts.slurp { st.outer_array = true }
	return st
}

@(private = "file")
check_one_path :: proc(fc: ^Filter_Checker, root: State, steps: []tape.Step, attr := "") {
	st := root
	for step, i in steps {
		if st.kind == .Any || fc.err != nil { return }
		if fc.steps_used >= fc.max_steps { fc.truncated = true; return }
		fc.steps_used += 1
		next: State
		ok: bool
		switch s in step {
		case tape.Name:    next, ok = step_name(fc, st, string(s), steps[:i + 1])
		case tape.Index:   next, ok = step_index(fc, st, int(s), steps[:i + 1])
		case tape.Slice:   next, ok = step_slice(fc, st, s, steps[:i + 1])
		case tape.All:     next, ok = step_all(fc, st, steps[:i + 1])
		case tape.Descend: return
		}
		if !ok { return }
		st = next
	}
	if len(attr) > 0 && st.kind == .Branches && fc.err == nil {
		check_attr_step(fc, st, attr, steps)
	}
}

// Validates a static XML attribute access (`.&attr`) against `rules.Node.attributes` across all reachable branches.
// Sound-first: rejects only when every reachable branch constrains attributes and forbids `attr`.
@(private = "file")
check_attr_step :: proc(fc: ^Filter_Checker, st: State, attr: string, prefix: []tape.Step) {
	if attr == "xmlns" || strings.has_prefix(attr, "xmlns:") || strings.has_prefix(attr, "xsi:") { return }
	d := fc.desc
	cands := make([dynamic]string, fc.scratch)
	for br in st.branches {
		branch_allows := true
		for id in br {
			n := &d.nodes[id]
			ao, has_a := rules.node_attributes(n)
			if !has_a { continue }
			o := &d.objects[ao]
			matched := false
			for m in o.members {
				if m.only_required { continue }
				if m.name == attr {
					matched = true
					if m.node != rules.NONE && is_false_node(d, m.node) {
						branch_allows = false
					}
					break
				}
				if m.name != "" && (m.node == rules.NONE || !is_false_node(d, m.node)) && !slice.contains(cands[:], m.name) {
					append(&cands, m.name)
				}
			}
			if !matched && o.additional != rules.NONE && is_false_node(d, o.additional) {
				branch_allows = false
			}
			if !branch_allows { break }
		}
		if branch_allows { return }
	}
	at_step := strings.concatenate({"@", attr}, fc.scratch)
	sugg := best_did_you_mean(attr, cands[:])
	at_sugg := strings.concatenate({"@", sugg}, fc.scratch) if sugg != "" else ""
	emit_unknown_member(fc, prefix, at_step, at_sugg)
}

// Expands `ids`, keeps satisfiable branches, and appends into `out` up to `fc.max_branches`.
// Returns `(added_any, became_open)`.
@(private = "file")
expand_into :: proc(fc: ^Filter_Checker, ids: []rules.Node_Index, out: ^[dynamic]Branch) -> (added_any, is_open: bool) {
	if len(ids) == 0 { return true, true }
	sub, complete := expand_nodes(fc, ids)
	if !complete {
		fc.truncated = true
		return true, true
	}
	for sb in sub {
		if branch_kinds(fc.desc, sb) == {} { continue }
		added_any = true
		if len(out^) >= fc.max_branches {
			fc.truncated = true
			return true, true
		}
		append(out, sb)
	}
	return added_any, false
}

// Resolves object member `key` across conjunction `br`, appending constraining child nodes to `child_ids`.
@(private = "file")
resolve_branch_member :: proc(fc: ^Filter_Checker, br: Branch, key: string, child_ids: ^[dynamic]rules.Node_Index) -> (rejected: bool) {
	d := fc.desc
	evaluated, has_dep_schema := false, false
	for id in br {
		n := &d.nodes[id]
		if n.object < 0 { continue }
		o := &d.objects[n.object]
		for dep in o.dependents {
			if dep.node != nil { has_dep_schema = true; break }
		}
		if o.keys != rules.NONE && is_false_node(d, o.keys) { return true }
		matched := false
		for m in o.members {
			if !m.only_required && m.name == key {
				matched, evaluated = true, true
				append_unique_node(child_ids, m.node)
			}
		}
		for pat in o.patterns {
			if pattern_matches(fc, pat.expression, key) {
				matched, evaluated = true, true
				append_unique_node(child_ids, pat.node)
			}
		}
		if !matched && o.additional != rules.NONE {
			evaluated = true
			if is_false_node(d, o.additional) { return true }
			append_unique_node(child_ids, o.additional)
		}
	}
	if !evaluated && !has_dep_schema {
		for id in br {
			if u, has_u := d.nodes[id].unevaluated_properties.?; has_u && u != rules.NONE {
				if is_false_node(d, u) { return true }
				append_unique_node(child_ids, u)
			}
		}
	}
	return false
}

// Resolves non-negative array index `idx` across conjunction `br`, appending child nodes to `child_ids`.
@(private = "file")
resolve_branch_index :: proc(d: ^rules.Description, br: Branch, idx: int, child_ids: ^[dynamic]rules.Node_Index) -> (oob: bool, oob_len: int) {
	oob_len = -1
	evaluated := false
	for id in br {
		n := &d.nodes[id]
		if mi, has_mi := n.rules.max_items.?; has_mi && u64(idx) >= mi {
			return true, int(mi)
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
				if is_false_node(d, ui) { return true, max_prefix_len_in_branch(d, br) }
				append_unique_node(child_ids, ui)
			}
		}
	}
	return false, -1
}

@(private = "file")
step_name :: proc(fc: ^Filter_Checker, st: State, key: string, prefix: []tape.Step) -> (State, bool) {
	if st.kind == .Any { return {kind = .Any}, true }
	if st.outer_array || st.kind == .Array_Of_Kinds {
		emit_wrong_type(fc, prefix, format_step_label(fc, tape.Name(key)), "object", "array")
		return {}, false
	}
	if st.kind == .Kinds {
		if .Object in st.kinds { return {kind = .Kinds, kinds = {.String}} if st.csv_row else {kind = .Any}, true }
		emit_wrong_type(fc, prefix, format_step_label(fc, tape.Name(key)), "object", format_kinds(fc, st.kinds))
		return {}, false
	}

	d := fc.desc
	all_kinds: rules.Kinds
	has_object, accepted, any_open := false, false, false
	next_branches := make([dynamic]Branch, 0, 8, fc.scratch)
	candidates := make([dynamic]string, 0, 8, fc.scratch)
	child_ids := make([dynamic]rules.Node_Index, 0, 4, fc.scratch)

	for br in st.branches {
		if fc.steps_used >= fc.max_steps { fc.truncated = true; return {kind = .Any}, true }
		fc.steps_used += 1
		bk := branch_kinds(d, br)
		if bk == {} { continue }
		all_kinds |= bk
		if .Object not_in bk { continue }
		has_object = true

		clear(&child_ids)
		if resolve_branch_member(fc, br, key, &child_ids) {
			collect_branch_member_candidates(d, br, key, &candidates)
			continue
		}
		added, opened := expand_into(fc, child_ids[:], &next_branches)
		if added {
			accepted = true
			any_open ||= opened
		} else {
			collect_branch_member_candidates(d, br, key, &candidates)
		}
	}

	if !has_object {
		emit_wrong_type(fc, prefix, format_step_label(fc, tape.Name(key)), "object", format_kinds(fc, all_kinds))
		return {}, false
	}
	if !accepted {
		emit_unknown_member(fc, prefix, key, best_did_you_mean(key, candidates[:]))
		return {}, false
	}
	if st.csv_row { return {kind = .Kinds, kinds = {.String}}, true }
	return ({kind = .Any} if any_open else {kind = .Branches, branches = next_branches[:]}), true
}

@(private = "file")
step_index :: proc(fc: ^Filter_Checker, st: State, idx: int, prefix: []tape.Step) -> (State, bool) {
	if st.kind == .Any { return {kind = .Any}, true }
	if st.outer_array { inner := st; inner.outer_array = false; return inner, true }
	if st.kind == .Array_Of_Kinds { return {kind = .Kinds, kinds = {.String} if st.csv_row else st.kinds}, true }
	if st.kind == .Kinds {
		if .Array in st.kinds { return {kind = .Kinds, kinds = {.String}} if st.csv_row else {kind = .Any}, true }
		emit_wrong_type(fc, prefix, format_step_label(fc, tape.Index(idx)), "array", format_kinds(fc, st.kinds))
		return {}, false
	}

	d := fc.desc
	all_kinds: rules.Kinds
	has_array, accepted, any_open := false, false, false
	max_tuple_len := -1
	next_branches := make([dynamic]Branch, 0, 8, fc.scratch)
	child_ids := make([dynamic]rules.Node_Index, 0, 4, fc.scratch)

	for br in st.branches {
		if fc.steps_used >= fc.max_steps { fc.truncated = true; return {kind = .Any}, true }
		fc.steps_used += 1
		bk := branch_kinds(d, br)
		if bk == {} { continue }
		all_kinds |= bk
		if .Array not_in bk { continue }
		has_array = true

		if idx < 0 {
			neg_mag := u64(0) - u64(i64(idx))
			oob, oob_len := false, -1
			has_items := false
			for id in br {
				n := &d.nodes[id]
				if mi, has_mi := n.rules.max_items.?; has_mi && neg_mag > mi {
					oob = true
					oob_len = int(mi) if (oob_len < 0 || int(mi) < oob_len) else oob_len
				}
				if n.array >= 0 {
					arr := &d.arrays[n.array]
					if arr.items != rules.NONE {
						has_items = true
						if is_false_node(d, arr.items) && neg_mag > u64(len(arr.prefix)) {
							oob = true
							plen := len(arr.prefix)
							oob_len = plen if (oob_len < 0 || plen < oob_len) else oob_len
						}
					}
				}
			}
			if !has_items {
				for id in br {
					if ui, has_ui := d.nodes[id].unevaluated_items.?; has_ui && ui != rules.NONE && is_false_node(d, ui) {
						plen := max_prefix_len_in_branch(d, br)
						if neg_mag > u64(plen) {
							oob = true
							oob_len = plen if (oob_len < 0 || plen < oob_len) else oob_len
						}
					}
				}
			}
			if oob { max_tuple_len = max(max_tuple_len, oob_len); continue }
			elem_open, elem_any := collect_branch_array_elements(fc, br, &next_branches)
			accepted = true
			if elem_open || !elem_any { any_open = true }
			continue
		}

		clear(&child_ids)
		if oob, oob_len := resolve_branch_index(d, br, idx, &child_ids); oob {
			max_tuple_len = max(max_tuple_len, oob_len)
			continue
		}
		added, opened := expand_into(fc, child_ids[:], &next_branches)
		if added {
			accepted = true
			any_open ||= opened
		} else {
			max_tuple_len = max(max_tuple_len, max_prefix_len_in_branch(d, br))
		}
	}

	if !has_array {
		emit_wrong_type(fc, prefix, format_step_label(fc, tape.Index(idx)), "array", format_kinds(fc, all_kinds))
		return {}, false
	}
	if !accepted {
		emit_oob(fc, prefix, idx, max(max_tuple_len, 0))
		return {}, false
	}
	if st.csv_row { return {kind = .Kinds, kinds = {.String}}, true }
	return ({kind = .Any} if any_open else {kind = .Branches, branches = next_branches[:]}), true
}

@(private = "file")
step_slice :: proc(fc: ^Filter_Checker, st: State, sl: tape.Slice, prefix: []tape.Step) -> (State, bool) {
	allow_string := fc.opts.lang == .Jq
	allowed := rules.Kinds{.Array, .String} if allow_string else rules.Kinds{.Array}
	expected := "array or string" if allow_string else "array"

	if st.kind == .Any { return {kind = .Any}, true }
	if st.outer_array {
		if fc.opts.lang == .Jsonpath { inner := st; inner.outer_array = false; return inner, true }
		return {kind = .Any}, true
	}
	if st.kind == .Array_Of_Kinds {
		if fc.opts.lang == .Jsonpath { return {kind = .Kinds, kinds = {.String} if st.csv_row else st.kinds}, true }
		return {kind = .Any}, true
	}
	if st.kind == .Kinds {
		if st.kinds & allowed != {} { return {kind = .Any}, true }
		emit_wrong_type(fc, prefix, format_step_label(fc, sl), expected, format_kinds(fc, st.kinds))
		return {}, false
	}

	all_kinds: rules.Kinds
	matched, any_open := false, false
	next_branches := make([dynamic]Branch, 0, 8, fc.scratch)
	for br in st.branches {
		bk := branch_kinds(fc.desc, br)
		if bk == {} { continue }
		all_kinds |= bk
		if bk & allowed == {} { continue }
		matched = true
		if fc.opts.lang == .Jsonpath && .Array in bk {
			elem_open, _ := collect_branch_array_elements(fc, br, &next_branches)
			any_open ||= elem_open
		} else {
			any_open = true
		}
	}
	if !matched {
		emit_wrong_type(fc, prefix, format_step_label(fc, sl), expected, format_kinds(fc, all_kinds))
		return {}, false
	}
	if st.csv_row && fc.opts.lang == .Jsonpath { return {kind = .Kinds, kinds = {.String}}, true }
	return ({kind = .Any} if (any_open || len(next_branches) == 0) else {kind = .Branches, branches = next_branches[:]}), true
}

@(private = "file")
step_all :: proc(fc: ^Filter_Checker, st: State, prefix: []tape.Step) -> (State, bool) {
	if st.kind == .Any { return {kind = .Any}, true }
	if st.outer_array { inner := st; inner.outer_array = false; return inner, true }
	if st.kind == .Array_Of_Kinds { return {kind = .Kinds, kinds = {.String} if st.csv_row else st.kinds}, true }
	if st.kind == .Kinds {
		if st.kinds & {.Array, .Object} != {} { return {kind = .Kinds, kinds = {.String}} if st.csv_row else {kind = .Any}, true }
		emit_wrong_type(fc, prefix, format_step_label(fc, tape.All{}), "array or object", format_kinds(fc, st.kinds))
		return {}, false
	}

	all_kinds: rules.Kinds
	matched, any_open := false, false
	next_branches := make([dynamic]Branch, 0, 8, fc.scratch)
	for br in st.branches {
		if fc.steps_used >= fc.max_steps { fc.truncated = true; return {kind = .Any}, true }
		fc.steps_used += 1
		bk := branch_kinds(fc.desc, br)
		if bk == {} { continue }
		all_kinds |= bk
		if bk & {.Array, .Object} == {} { continue }
		matched = true
		if .Array in bk {
			elem_open, _ := collect_branch_array_elements(fc, br, &next_branches)
			any_open ||= elem_open
		}
		if .Object in bk {
			any_open ||= collect_branch_object_values(fc, br, &next_branches)
		}
	}
	if !matched {
		emit_wrong_type(fc, prefix, format_step_label(fc, tape.All{}), "array or object", format_kinds(fc, all_kinds))
		return {}, false
	}
	if st.csv_row { return {kind = .Kinds, kinds = {.String}}, true }
	return ({kind = .Any} if (any_open || len(next_branches) == 0) else {kind = .Branches, branches = next_branches[:]}), true
}

@(private = "file")
unwrap_array_state :: proc(fc: ^Filter_Checker, st: State) -> State {
	if st.kind != .Branches { return {kind = .Any} }
	next_branches := make([dynamic]Branch, 0, 8, fc.scratch)
	any_open := false
	for br in st.branches {
		if .Array not_in branch_kinds(fc.desc, br) { continue }
		elem_open, _ := collect_branch_array_elements(fc, br, &next_branches)
		any_open ||= elem_open
	}
	return {kind = .Any} if (any_open || len(next_branches) == 0) else {kind = .Branches, branches = next_branches[:]}
}

@(private = "file")
collect_branch_array_elements :: proc(fc: ^Filter_Checker, br: Branch, out: ^[dynamic]Branch) -> (is_open, added_any: bool) {
	d := fc.desc
	max_pref := max_prefix_len_in_branch(d, br)
	ids := make([dynamic]rules.Node_Index, 0, 4, fc.scratch)

	// Prefix positions 0 ..< max_pref plus one representative tail position `max_pref`.
	for i in 0 ..= max_pref {
		clear(&ids)
		if oob, _ := resolve_branch_index(d, br, i, &ids); oob { continue }
		added, opened := expand_into(fc, ids[:], out)
		if opened { return true, true }
		added_any ||= added
	}
	return false, added_any
}

@(private = "file")
collect_branch_object_values :: proc(fc: ^Filter_Checker, br: Branch, out: ^[dynamic]Branch) -> (is_open: bool) {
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
			_, opened := expand_into(fc, []rules.Node_Index{pat.node}, out)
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
		if resolve_branch_member(fc, br, name, &child_ids) { continue }
		if _, opened := expand_into(fc, child_ids[:], out); opened { return true }
	}
	if !any_closed {
		if !has_add_schema { return true }
		if _, opened := expand_into(fc, add_ids[:], out); opened { return true }
	}
	return false
}

// ---- Schema & Regex Helpers ----

@(private = "file")
expand_nodes :: proc(fc: ^Filter_Checker, ids: []rules.Node_Index) -> (out: []Branch, complete: bool) {
	raw, ok := rules.branches(fc.desc, ids, choices = true, limit = fc.max_branches, allocator = fc.scratch, scratch = fc.scratch)
	if !ok { return nil, false }
	res, err := make([]Branch, len(raw), fc.scratch)
	if err != nil { fc.err = err; return nil, false }
	for b, i in raw { res[i] = b[:] }
	return res, true
}

@(private = "file")
is_false_node :: proc "contextless" (d: ^rules.Description, id: rules.Node_Index) -> bool {
	if id == rules.NONE || int(id) >= len(d.nodes) { return false }
	end, _ := rules.ref_end(d, id)
	return end != rules.NONE && int(end) < len(d.nodes) && d.nodes[end].kinds == {}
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

@(private = "file")
branch_kinds :: proc "contextless" (d: ^rules.Description, ids: Branch) -> rules.Kinds {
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

@(private = "file")
state_kinds :: proc "contextless" (d: ^rules.Description, st: State) -> rules.Kinds {
	if st.outer_array || st.kind == .Array_Of_Kinds { return {.Array} }
	switch st.kind {
	case .Any:            return rules.EVERY_KIND
	case .Kinds:          return st.kinds
	case .Array_Of_Kinds: return {.Array}
	case .Branches:
		k: rules.Kinds
		for br in st.branches { k |= branch_kinds(d, br) }
		return k
	}
	return rules.EVERY_KIND
}

@(private = "file")
max_prefix_len_in_branch :: proc "contextless" (d: ^rules.Description, br: Branch) -> int {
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

@(private = "file")
pattern_matches :: proc(fc: ^Filter_Checker, expr, key: string) -> bool {
	entry, found := &fc.regex_cache[expr]
	if !found {
		re, rerr := regex.compile(expr, .Ecma, {}, fc.scratch, fc.scratch, automaton = false)
		fc.regex_cache[expr] = {valid = rerr.kind == .None, re = re}
		entry = &fc.regex_cache[expr]
	}
	if !entry.valid { return true } // fail open on uncompilable regex (zero false positives)
	if !fc.has_re_sc {
		sc, serr := regex.scratch_make(fc.scratch)
		if serr.kind != .None { return true }
		fc.re_scratch, fc.has_re_sc = sc, true
	}
	matched, serr := regex.search(&entry.re, key, 0, nil, &fc.re_scratch, REGEX_STEP_LIMIT)
	return true if serr.kind != .None else matched
}

@(private = "file")
collect_branch_member_candidates :: proc(d: ^rules.Description, br: Branch, exclude: string, out: ^[dynamic]string) {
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

// ---- "Did You Mean?" Bounded Damerau-Levenshtein ----

@(private = "file")
ascii_lower :: #force_inline proc "contextless" (c: u8) -> u8 {
	return c + ('a' - 'A') if (c >= 'A' && c <= 'Z') else c
}

@(private = "file")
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

@(private = "file")
best_did_you_mean :: proc "contextless" (key: string, candidates: []string) -> string {
	if len(key) == 0 || len(candidates) == 0 || len(key) > EDIT_DIST_MAX_LEN { return "" }
	max_dist := 1 if len(key) <= 2 else (2 if len(key) <= 5 else min(3, len(key) / 2))
	best, best_ci, best_cs := "", max_dist + 1, max_dist + 2
	for cand in candidates {
		if len(cand) == 0 || len(cand) > EDIT_DIST_MAX_LEN || abs(len(key) - len(cand)) > max_dist { continue }
		ci := damerau_levenshtein(key, cand, fold_case = true)
		if ci > max_dist { continue }
		cs := damerau_levenshtein(key, cand, fold_case = false)
		if best == "" || ci < best_ci || (ci == best_ci && (cs < best_cs || (cs == best_cs && cand < best))) {
			best, best_ci, best_cs = cand, ci, cs
		}
	}
	return best
}

// ---- Formatting & Deduplicated Error Emission ----

@(private = "file")
is_simple_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 { return false }
	c0 := s[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_') { return false }
	for c in transmute([]u8)s[1:] {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') { return false }
	}
	return true
}

@(private = "file")
format_step_label :: proc(fc: ^Filter_Checker, step: tape.Step) -> string {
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
			if is_simple_ident(name) { fmt.sbprintf(&sb, ".%s", name) } else if fc.opts.lang == .Jq && i == 0 { fmt.sbprintf(&sb, ".[%q]", name) } else { fmt.sbprintf(&sb, "[%q]", name) }
		case tape.Index:
			if fc.opts.lang == .Jq && i == 0 { strings.write_byte(&sb, '.') }
			fmt.sbprintf(&sb, "[%d]", int(s))
		case tape.All:
			strings.write_string(&sb, "[*]" if fc.opts.lang == .Jsonpath else (".[]" if i == 0 else "[]"))
		case tape.Slice:
			if fc.opts.lang == .Jq && i == 0 { strings.write_byte(&sb, '.') }
			strings.write_string(&sb, format_step_label(fc, s))
		case tape.Descend:
			strings.write_string(&sb, "..")
		}
	}
	if strings.builder_len(sb) == 0 { strings.write_byte(&sb, '.') }
	return strings.to_string(sb)
}

@(private = "file")
format_kinds :: proc(fc: ^Filter_Checker, kinds: rules.Kinds) -> string {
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

@(private = "file")
emit_unknown_member :: proc(fc: ^Filter_Checker, prefix: []tape.Step, key, suggestion: string) {
	push_error(fc, {kind = .Unknown_Member, path = format_path(fc, prefix), step = key, suggestion = suggestion})
}

@(private = "file")
emit_wrong_type :: proc(fc: ^Filter_Checker, prefix: []tape.Step, step_label, expected, actual: string) {
	push_error(fc, {kind = .Wrong_Type, path = format_path(fc, prefix), step = step_label, expected = expected, actual = actual})
}

@(private = "file")
emit_oob :: proc(fc: ^Filter_Checker, prefix: []tape.Step, idx, tuple_len: int) {
	push_error(fc, {kind = .Index_Out_Of_Bounds, path = format_path(fc, prefix), step = format_step_label(fc, tape.Index(idx)), tuple_len = tuple_len, index = idx})
}
