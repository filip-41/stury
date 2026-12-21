// Shared streaming-vs-document schema check parity helpers and compact `rules.Description` builders.
package testkit

import "base:runtime"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import srules "stury:lib/schema/rules"

// Compact field descriptor for `rules_compile_object_plan` / `rules_compile_rows_plan`.
Rule_Field :: struct {
	name:       string,
	kinds:      srules.Kinds,
	rules:      srules.Rules,
	required:   bool,
	// When `item_kinds != {}`, the field is an array whose `items` use `item_kinds` / `item_rules` and `unique`.
	item_kinds: srules.Kinds,
	item_rules: srules.Rules,
	unique:     bool,
}

rules_add_scalar :: proc(d: ^srules.Description, kinds: srules.Kinds, r := srules.Rules{}) -> srules.Node_Index {
	idx := srules.Node_Index(len(d.nodes))
	append(&d.nodes, srules.Node{kinds = kinds, rules = r, array = -1, object = -1})
	return idx
}

rules_add_false :: proc(d: ^srules.Description) -> srules.Node_Index {
	return rules_add_scalar(d, {})
}

rules_add_array :: proc(d: ^srules.Description, items: srules.Node_Index, unique := false, contains := srules.NONE) -> srules.Node_Index {
	arr_idx := i32(len(d.arrays))
	append(&d.arrays, srules.Array{items = items, contains = contains})
	idx := srules.Node_Index(len(d.nodes))
	append(&d.nodes, srules.Node{kinds = {.Array}, rules = {unique = unique}, array = arr_idx, object = -1})
	return idx
}

rules_add_object :: proc(d: ^srules.Description, members: []srules.Member, additional: srules.Node_Index) -> srules.Node_Index {
	cloned := make([]srules.Member, len(members), d.allocator)
	copy(cloned, members)
	obj_idx := i32(len(d.objects))
	append(&d.objects, srules.Object{members = cloned, additional = additional, keys = srules.NONE})
	idx := srules.Node_Index(len(d.nodes))
	append(&d.nodes, srules.Node{kinds = {.Object}, array = -1, object = obj_idx})
	return idx
}

@(private = "file")
build_fields_object :: proc(d: ^srules.Description, fields: []Rule_Field, additional: srules.Node_Index) -> srules.Node_Index {
	members := make([]srules.Member, len(fields), d.allocator)
	for f, i in fields {
		node: srules.Node_Index
		if f.item_kinds != {} {
			item_n := rules_add_scalar(d, f.item_kinds, f.item_rules)
			node = rules_add_array(d, item_n, f.unique)
		} else {
			node = rules_add_scalar(d, f.kinds, f.rules)
		}
		members[i] = {name = f.name, node = node, required = f.required}
	}
	obj_idx := i32(len(d.objects))
	append(&d.objects, srules.Object{members = members, additional = additional, keys = srules.NONE})
	idx := srules.Node_Index(len(d.nodes))
	append(&d.nodes, srules.Node{kinds = {.Object}, array = -1, object = obj_idx})
	return idx
}

// Compiles a flat object schema with `fields` (optionally wrapped in nested single-member objects `wrappers`,
// outermost first, e.g. `{"book"}` or `{"server"}`).
rules_compile_object_plan :: proc(
	t: ^testing.T,
	fields: []Rule_Field,
	wrappers: []string = nil,
	allow_additional := false,
	loc := #caller_location,
) -> check.Plan {
	d: srules.Description
	d.allocator = context.allocator
	defer srules.description_destroy(&d)

	additional := srules.NONE if allow_additional else rules_add_false(&d)
	cur := build_fields_object(&d, fields, additional)
	for i := len(wrappers) - 1; i >= 0; i -= 1 {
		m := [1]srules.Member{{name = wrappers[i], node = cur, required = true}}
		cur = rules_add_object(&d, m[:], additional)
	}
	d.root = cur

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None, loc = loc)
	return plan
}

// Compiles an array-of-objects schema (e.g. DSV rows) with `fields`.
rules_compile_rows_plan :: proc(
	t: ^testing.T,
	fields: []Rule_Field,
	allow_additional := false,
	loc := #caller_location,
) -> check.Plan {
	d: srules.Description
	d.allocator = context.allocator
	defer srules.description_destroy(&d)

	additional := srules.NONE if allow_additional else rules_add_false(&d)
	row_n := build_fields_object(&d, fields, additional)
	d.root = rules_add_array(&d, row_n)

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None, loc = loc)
	return plan
}

// Checks that streaming `r_s` and `r_ss` (with `sink_s`) agree with `reads.build` + `check.check_document` (both
// without and with a sink) on `src` against `plan`. Takes ownership of `r_s`, `r_ss`, and `sink_s` and destroys them.
check_parity :: proc(
	t: ^testing.T, plan: ^check.Plan, reads: ^tape.Reads, f: ^tape.Format, src: []u8, want_valid: bool,
	r_s, r_ss: check.Result, sink_s: ^check.Sink,
	opts := check.Options{}, build_opts := tape.Options{}, check_err := false, loc := #caller_location,
) {
	r_s, r_ss := r_s, r_ss
	defer check.result_destroy(&r_s)
	defer check.result_destroy(&r_ss)
	defer if sink_s != nil {
		check.sink_destroy(sink_s)
	}

	testing.expectf(t, r_s.valid == want_valid, "%s stream: got %v want %v", f.name, r_s.valid, want_valid, loc = loc)
	testing.expect_value(t, r_ss.valid, want_valid, loc = loc)

	doc, berr := reads.build(f, src, build_opts, context.allocator)
	defer tape.destroy(&doc)
	if !testing.expect_value(t, berr, nil, loc = loc) {
		return
	}

	r_d := check.check_document(&doc, plan, opts)
	defer check.result_destroy(&r_d)
	testing.expect_value(t, r_d.valid, want_valid, loc = loc)

	sink_d: check.Sink
	check.sink_init(&sink_d)
	defer check.sink_destroy(&sink_d)
	r_ds := check.check_document(&doc, plan, opts, &sink_d)
	defer check.result_destroy(&r_ds)
	testing.expect_value(t, r_ds.valid, want_valid, loc = loc)
	if sink_s != nil {
		if testing.expect_value(t, len(sink_s.entries), len(sink_d.entries), loc = loc) {
			for se, i in sink_s.entries {
				de := sink_d.entries[i]
				testing.expectf(t, se.kind == de.kind && se.at == de.at && se.keyword == de.keyword,
					"sink[%d]: stream={%v,%d,%q} doc={%v,%d,%q}", i, se.kind, se.at, se.keyword, de.kind, de.at, de.keyword, loc = loc)
			}
		}
	}

	if check_err && !want_valid {
		testing.expect_value(t, r_s.err.kind, r_d.err.kind, loc = loc)
		testing.expect_value(t, r_s.err.at, r_d.err.at, loc = loc)
		testing.expect_value(t, r_s.err.keyword, r_d.err.keyword, loc = loc)
		testing.expect_value(t, r_s.err.expected, r_d.err.expected, loc = loc)
	}
}

Check_Case :: struct {
	src:   []u8,
	valid: bool,
}

Check_Str_Case :: struct {
	input: string,
	valid: bool,
}

Check_Spec_Case :: struct($S: typeid) {
	spec:  S,
	input: string,
	valid: bool,
}

@(private = "file")
check_parity_run :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	reads: ^tape.Reads,
	f: ^tape.Format,
	src: []u8,
	want_valid: bool,
	check_fn: proc(src: []u8, plan: ^check.Plan, sink: ^check.Sink) -> check.Result,
	opts: check.Options,
	build_opts: tape.Options,
	check_err: bool,
	loc: runtime.Source_Code_Location,
) {
	r_s := check_fn(src, plan, nil)
	sink_s: check.Sink
	check.sink_init(&sink_s)
	r_ss := check_fn(src, plan, &sink_s)
	check_parity(t, plan, reads, f, src, want_valid, r_s, r_ss, &sink_s, opts, build_opts, check_err, loc)
}

check_parity_cases_bytes :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	reads: ^tape.Reads,
	f: ^tape.Format,
	cases: []Check_Case,
	check_fn: proc(src: []u8, plan: ^check.Plan, sink: ^check.Sink) -> check.Result,
	opts := check.Options{},
	build_opts := tape.Options{},
	check_err := false,
	loc := #caller_location,
) {
	for c in cases {
		check_parity_run(t, plan, reads, f, c.src, c.valid, check_fn, opts, build_opts, check_err, loc)
	}
}

check_parity_cases_str :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	reads: ^tape.Reads,
	f: ^tape.Format,
	cases: []Check_Str_Case,
	check_fn: proc(src: []u8, plan: ^check.Plan, sink: ^check.Sink) -> check.Result,
	opts := check.Options{},
	build_opts := tape.Options{},
	check_err := false,
	loc := #caller_location,
) {
	for c in cases {
		check_parity_run(t, plan, reads, f, transmute([]u8)c.input, c.valid, check_fn, opts, build_opts, check_err, loc)
	}
}

check_parity_cases_spec :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	cases: []Check_Spec_Case($S),
	reads_fn: proc(s: S) -> ^tape.Reads,
	as_fn: proc(s: S) -> ^tape.Format,
	check_fn: proc(src: []u8, plan: ^check.Plan, spec: S, sink: ^check.Sink) -> check.Result,
	opts := check.Options{},
	build_opts := tape.Options{},
	check_err := false,
	loc := #caller_location,
) {
	for c in cases {
		src := transmute([]u8)c.input
		r_s := check_fn(src, plan, c.spec, nil)
		sink_s: check.Sink
		check.sink_init(&sink_s)
		r_ss := check_fn(src, plan, c.spec, &sink_s)
		check_parity(t, plan, reads_fn(c.spec), as_fn(c.spec), src, c.valid, r_s, r_ss, &sink_s, opts, build_opts, check_err, loc)
	}
}

check_parity_cases :: proc {
	check_parity_cases_bytes,
	check_parity_cases_str,
	check_parity_cases_spec,
}
