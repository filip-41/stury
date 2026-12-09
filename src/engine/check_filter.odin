package engine

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/rules"

// Sound-first static filter-against-schema checker for `jq`, `jsonpath`, and `sql`,
// over both JSON Schema and SQL DDL (`rules.Description`).

Filter_Lang :: enum u8 {
	Jq,
	Jsonpath,
	Sql,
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

// Diagnostic message for `e`, owned by `allocator`.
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

@(private) Filter_State_Kind :: enum u8 { Any, Kinds, Array_Of_Kinds, Branches }
@(private) Filter_Branch :: []rules.Node_Index

@(private)
Filter_State :: struct {
	kind:        Filter_State_Kind,
	kinds:       rules.Kinds,
	branches:    []Filter_Branch,
	outer_array: bool, // `-s` synthetic array wrapper around this state
	csv_row:     bool, // at a CSV/TSV row without `--infer`: stepping into a cell yields `.String`
}

@(private)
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
	regex_cache:  Regex_Cache,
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
		errors       = make([dynamic]Filter_Error, 0, 4, allocator) or_return,
	}
	regex_cache_init(&fc.regex_cache, scratch)
	ok := false
	defer {
		regex_cache_destroy(&fc.regex_cache)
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
build_root_state :: proc(fc: ^Filter_Checker) -> Filter_State {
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
	brs, complete := filter_expand_nodes(fc, root_ids[:])
	if !complete { fc.truncated = true; return {kind = .Any} }
	st := Filter_State{kind = .Branches, branches = brs}

	if opts.cells {
		rk := filter_state_kinds(fc.desc, st)
		if opts.no_header {
			if .Array in rk && .Object not_in rk {
				elem := filter_unwrap_array_state(fc, st)
				ek := filter_state_kinds(fc.desc, elem)
				if elem.kind == .Any || (.Object in ek && .Array not_in ek) {
					st = {kind = .Array_Of_Kinds, kinds = inferred_cell_kinds(opts.infer)}
				} else if .Array in ek {
					st = elem
				}
			} else {
				st = {kind = .Array_Of_Kinds, kinds = inferred_cell_kinds(opts.infer)}
			}
		} else if .Array in rk && .Object not_in rk {
			st = filter_unwrap_array_state(fc, st)
		}
		st.csv_row = !opts.infer
	} else if opts.lang == .Sql {
		// SQL queries operate over rows; unwrap a top-level array-of-rows schema to the element row schema.
		rk := filter_state_kinds(fc.desc, st)
		if .Array in rk && .Object not_in rk {
			st = filter_unwrap_array_state(fc, st)
		}
	}
	if opts.slurp { st.outer_array = true }
	return st
}

@(private = "file")
check_one_path :: proc(fc: ^Filter_Checker, root: Filter_State, steps: []tape.Step, attr := "") {
	st := root
	for step, i in steps {
		if st.kind == .Any || fc.err != nil { return }
		if fc.steps_used >= fc.max_steps { fc.truncated = true; return }
		fc.steps_used += 1
		next: Filter_State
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
check_attr_step :: proc(fc: ^Filter_Checker, st: Filter_State, attr: string, prefix: []tape.Step) {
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
	sugg := did_you_mean(attr, cands[:])
	at_sugg := strings.concatenate({"@", sugg}, fc.scratch) if sugg != "" else ""
	filter_emit_unknown_member(fc, prefix, at_step, at_sugg)
}

@(private = "file")
step_name :: proc(fc: ^Filter_Checker, st: Filter_State, key: string, prefix: []tape.Step) -> (Filter_State, bool) {
	if st.kind == .Any { return {kind = .Any}, true }
	if st.outer_array || st.kind == .Array_Of_Kinds {
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, tape.Name(key)), "object", "array")
		return {}, false
	}
	if st.kind == .Kinds {
		if .Object in st.kinds { return {kind = .Kinds, kinds = {.String}} if st.csv_row else {kind = .Any}, true }
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, tape.Name(key)), "object", filter_format_kinds(fc, st.kinds))
		return {}, false
	}

	d := fc.desc
	all_kinds: rules.Kinds
	has_object, accepted, any_open := false, false, false
	next_branches := make([dynamic]Filter_Branch, 0, 8, fc.scratch)
	candidates := make([dynamic]string, 0, 8, fc.scratch)
	child_ids := make([dynamic]rules.Node_Index, 0, 4, fc.scratch)

	for br in st.branches {
		if fc.steps_used >= fc.max_steps { fc.truncated = true; return {kind = .Any}, true }
		fc.steps_used += 1
		bk := filter_branch_kinds(d, br)
		if bk == {} { continue }
		all_kinds |= bk
		if .Object not_in bk { continue }
		has_object = true

		clear(&child_ids)
		rejected := resolve_branch_member(d, br, key, &fc.regex_cache, &child_ids, fail_open = true, strict_dependents = true)
		if rejected && fc.opts.lang == .Sql {
			// Unquoted SQL identifiers match schema property names case-insensitively.
			ci_key := ""
			for nid in br {
				if int(nid) >= len(d.nodes) { continue }
				n := &d.nodes[nid]
				if n.object < 0 { continue }
				for m in d.objects[n.object].members {
					if !m.only_required && m.name != "" && ascii_eq_fold(m.name, key) {
						ci_key = m.name
						break
					}
				}
				if ci_key != "" { break }
			}
			if ci_key != "" {
				clear(&child_ids)
				rejected = resolve_branch_member(d, br, ci_key, &fc.regex_cache, &child_ids, fail_open = true, strict_dependents = true)
			}
		}
		if rejected {
			filter_collect_branch_member_candidates(d, br, key, &candidates)
			continue
		}
		added, opened := filter_expand_into(fc, child_ids[:], &next_branches)
		if added {
			accepted = true
			any_open ||= opened
		} else {
			filter_collect_branch_member_candidates(d, br, key, &candidates)
		}
	}

	if !has_object {
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, tape.Name(key)), "object", filter_format_kinds(fc, all_kinds))
		return {}, false
	}
	if !accepted {
		filter_emit_unknown_member(fc, prefix, key, did_you_mean(key, candidates[:]))
		return {}, false
	}
	if st.csv_row { return {kind = .Kinds, kinds = {.String}}, true }
	return ({kind = .Any} if any_open else {kind = .Branches, branches = next_branches[:]}), true
}

@(private = "file")
step_index :: proc(fc: ^Filter_Checker, st: Filter_State, idx: int, prefix: []tape.Step) -> (Filter_State, bool) {
	if st.kind == .Any { return {kind = .Any}, true }
	if st.outer_array { inner := st; inner.outer_array = false; return inner, true }
	if st.kind == .Array_Of_Kinds { return {kind = .Kinds, kinds = {.String} if st.csv_row else st.kinds}, true }
	if st.kind == .Kinds {
		if .Array in st.kinds { return {kind = .Kinds, kinds = {.String}} if st.csv_row else {kind = .Any}, true }
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, tape.Index(idx)), "array", filter_format_kinds(fc, st.kinds))
		return {}, false
	}

	d := fc.desc
	all_kinds: rules.Kinds
	has_array, accepted, any_open := false, false, false
	max_tuple_len := -1
	next_branches := make([dynamic]Filter_Branch, 0, 8, fc.scratch)
	child_ids := make([dynamic]rules.Node_Index, 0, 4, fc.scratch)

	for br in st.branches {
		if fc.steps_used >= fc.max_steps { fc.truncated = true; return {kind = .Any}, true }
		fc.steps_used += 1
		bk := filter_branch_kinds(d, br)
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
					clamped := int(min(mi, u64(max(int))))
					oob_len = clamped if (oob_len < 0 || clamped < oob_len) else oob_len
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
						plen := filter_max_prefix_len_in_branch(d, br)
						if neg_mag > u64(plen) {
							oob = true
							oob_len = plen if (oob_len < 0 || plen < oob_len) else oob_len
						}
					}
				}
			}
			if oob { max_tuple_len = max(max_tuple_len, oob_len); continue }
			elem_open, elem_any := filter_collect_branch_array_elements(fc, br, &next_branches)
			accepted = true
			if elem_open || !elem_any { any_open = true }
			continue
		}

		clear(&child_ids)
		if oob, oob_len := filter_resolve_branch_index(d, br, idx, &child_ids); oob {
			max_tuple_len = max(max_tuple_len, oob_len)
			continue
		}
		added, opened := filter_expand_into(fc, child_ids[:], &next_branches)
		if added {
			accepted = true
			any_open ||= opened
		} else {
			max_tuple_len = max(max_tuple_len, filter_max_prefix_len_in_branch(d, br))
		}
	}

	if !has_array {
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, tape.Index(idx)), "array", filter_format_kinds(fc, all_kinds))
		return {}, false
	}
	if !accepted {
		filter_emit_oob(fc, prefix, idx, max(max_tuple_len, 0))
		return {}, false
	}
	if st.csv_row { return {kind = .Kinds, kinds = {.String}}, true }
	return ({kind = .Any} if any_open else {kind = .Branches, branches = next_branches[:]}), true
}

@(private = "file")
step_slice :: proc(fc: ^Filter_Checker, st: Filter_State, sl: tape.Slice, prefix: []tape.Step) -> (Filter_State, bool) {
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
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, sl), expected, filter_format_kinds(fc, st.kinds))
		return {}, false
	}

	all_kinds: rules.Kinds
	matched, any_open := false, false
	next_branches := make([dynamic]Filter_Branch, 0, 8, fc.scratch)
	for br in st.branches {
		bk := filter_branch_kinds(fc.desc, br)
		if bk == {} { continue }
		all_kinds |= bk
		if bk & allowed == {} { continue }
		matched = true
		if fc.opts.lang == .Jsonpath && .Array in bk {
			elem_open, _ := filter_collect_branch_array_elements(fc, br, &next_branches)
			any_open ||= elem_open
		} else {
			any_open = true
		}
	}
	if !matched {
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, sl), expected, filter_format_kinds(fc, all_kinds))
		return {}, false
	}
	if st.csv_row && fc.opts.lang == .Jsonpath { return {kind = .Kinds, kinds = {.String}}, true }
	return ({kind = .Any} if (any_open || len(next_branches) == 0) else {kind = .Branches, branches = next_branches[:]}), true
}

@(private = "file")
step_all :: proc(fc: ^Filter_Checker, st: Filter_State, prefix: []tape.Step) -> (Filter_State, bool) {
	if st.kind == .Any { return {kind = .Any}, true }
	if st.outer_array { inner := st; inner.outer_array = false; return inner, true }
	if st.kind == .Array_Of_Kinds { return {kind = .Kinds, kinds = {.String} if st.csv_row else st.kinds}, true }
	if st.kind == .Kinds {
		if st.kinds & {.Array, .Object} != {} { return {kind = .Kinds, kinds = {.String}} if st.csv_row else {kind = .Any}, true }
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, tape.All{}), "array or object", filter_format_kinds(fc, st.kinds))
		return {}, false
	}

	all_kinds: rules.Kinds
	matched, any_open := false, false
	next_branches := make([dynamic]Filter_Branch, 0, 8, fc.scratch)
	for br in st.branches {
		if fc.steps_used >= fc.max_steps { fc.truncated = true; return {kind = .Any}, true }
		fc.steps_used += 1
		bk := filter_branch_kinds(fc.desc, br)
		if bk == {} { continue }
		all_kinds |= bk
		if bk & {.Array, .Object} == {} { continue }
		matched = true
		if .Array in bk {
			elem_open, _ := filter_collect_branch_array_elements(fc, br, &next_branches)
			any_open ||= elem_open
		}
		if .Object in bk {
			any_open ||= filter_collect_branch_object_values(fc, br, &next_branches)
		}
	}
	if !matched {
		filter_emit_wrong_type(fc, prefix, filter_format_step_label(fc, tape.All{}), "array or object", filter_format_kinds(fc, all_kinds))
		return {}, false
	}
	if st.csv_row { return {kind = .Kinds, kinds = {.String}}, true }
	return ({kind = .Any} if (any_open || len(next_branches) == 0) else {kind = .Branches, branches = next_branches[:]}), true
}
