package check_test

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"

// ---------------------------------------------------------------------------
// Schema builders
// ---------------------------------------------------------------------------

const_str :: proc(b: ^mock.Desc_Builder, s: string) -> rules.Node_Index {
	n := mock.make_node({.String})
	n.const_of = s
	return mock.db_node(b, n)
}

obj_node :: proc(
	b: ^mock.Desc_Builder,
	members: []rules.Member = nil,
	additional := rules.NONE,
	keys := rules.NONE,
	patterns: []rules.Pattern = nil,
	dependents: []rules.Dependent = nil,
	r := rules.Rules{},
	kinds := rules.Kinds{.Object},
) -> rules.Node_Index {
	return mock.db_node(b, mock.db_object(b, {
		members    = members,
		additional = additional,
		keys       = keys,
		patterns   = patterns,
		dependents = dependents,
	}, r, kinds))
}

arr_node :: proc(
	b: ^mock.Desc_Builder,
	items := rules.NONE,
	prefix: []rules.Node_Index = nil,
	contains: Maybe(rules.Node_Index) = nil,
	evaluates_contains := false,
	min_contains: Maybe(u64) = nil,
	max_contains: Maybe(u64) = nil,
	r := rules.Rules{},
	kinds := rules.Kinds{.Array},
) -> rules.Node_Index {
	n := mock.make_node(kinds, r)
	n.array = mock.db_arr(b, rules.Array{
		prefix             = prefix,
		items              = items,
		contains           = contains,
		evaluates_contains = evaluates_contains,
		min_contains       = min_contains,
		max_contains       = max_contains,
	})
	return mock.db_node(b, n)
}

single_member_obj :: proc(b: ^mock.Desc_Builder, name: string, node: rules.Node_Index, required := false) -> rules.Node_Index {
	ms := make([]rules.Member, 1)
	defer delete(ms)
	ms[0] = {name = name, node = node, required = required}
	return obj_node(b, ms)
}

wrap_r :: proc(b: ^mock.Desc_Builder, inner: rules.Node_Index) -> rules.Node_Index {
	return single_member_obj(b, "r", inner, required = true)
}

compile_root :: proc(t: ^testing.T, b: ^mock.Desc_Builder, root: rules.Node_Index, loc := #caller_location) -> check.Plan {
	b.d.root = root
	return mock.db_compile(t, b, loc)
}

compile_single :: proc(t: ^testing.T, n: rules.Node, loc := #caller_location) -> check.Plan {
	b := mock.db_init()
	return compile_root(t, &b, mock.db_node(&b, n), loc)
}

// ---------------------------------------------------------------------------
// Expectations
// ---------------------------------------------------------------------------

expect_verdict :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	input: string,
	want_valid: bool,
	format: ^tape.Format = nil,
	opts := check.Options{},
	msg := "",
	loc := #caller_location,
) {
	r := mock.check_text(input, plan, format, opts)
	defer check.result_destroy(&r)
	if msg != "" {
		testing.expectf(t, r.valid == want_valid, "%s (got valid=%v, err=%v)", msg, r.valid, r.err.kind, loc = loc)
	} else {
		testing.expectf(t, r.valid == want_valid, "%q: got valid=%v (err=%v), want %v", input, r.valid, r.err.kind, want_valid, loc = loc)
	}
}

expect_err_kind :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	input: string,
	want_kind: check.Error_Kind,
	format: ^tape.Format = nil,
	opts := check.Options{},
	sink: ^check.Sink = nil,
	loc := #caller_location,
) {
	r := mock.check_text(input, plan, format, opts, sink)
	defer check.result_destroy(&r)
	testing.expect(t, !r.valid, loc = loc)
	testing.expect_value(t, r.err.kind, want_kind, loc = loc)
}

expect_err_loc :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	input: string,
	want_inst, want_kw_prefix: string,
	inst_prefix := false,
	loc := #caller_location,
) {
	r := mock.check_text(input, plan)
	defer check.result_destroy(&r)
	testing.expect(t, !r.valid, loc = loc)
	if inst_prefix {
		testing.expect(t, strings.has_prefix(r.err.instance_location, want_inst), loc = loc)
	} else {
		testing.expect_value(t, r.err.instance_location, want_inst, loc = loc)
	}
	testing.expect(t, strings.has_prefix(r.err.keyword_location, want_kw_prefix), loc = loc)
}

expect_verdict_error_parity :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	input: string,
	want_kind: check.Error_Kind = .None,
	want_kw := "",
	want_inst := "",
	loc := #caller_location,
) {
	rv := mock.check_text(input, plan)
	defer check.result_destroy(&rv)
	testing.expect(t, !rv.valid, loc = loc)

	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	rs := mock.check_text(input, plan, &mock.FMT, {}, &sink)
	defer check.result_destroy(&rs)
	testing.expect(t, !rs.valid, loc = loc)
	testing.expect(t, len(sink.entries) > 0, loc = loc)

	if want_kind != .None { testing.expect_value(t, rv.err.kind, want_kind, loc = loc) }
	if want_kw != "" { testing.expect_value(t, rv.err.keyword, want_kw, loc = loc) }
	if want_inst != "" { testing.expect_value(t, rv.err.instance_location, want_inst, loc = loc) }
	testing.expect_value(t, rv.err.kind, rs.err.kind, loc = loc)
	testing.expect_value(t, rv.err.keyword, rs.err.keyword, loc = loc)
	testing.expect_value(t, rv.err.instance_location, rs.err.instance_location, loc = loc)
	testing.expect_value(t, rv.err.keyword_location, rs.err.keyword_location, loc = loc)
}

expect_entries_equal :: proc(t: ^testing.T, a, b: []check.Check_Error, label: string, compare_at := false, loc := #caller_location) {
	testing.expectf(t, len(a) == len(b), "%s: sink len mismatch %d vs %d", label, len(a), len(b), loc = loc)
	if len(a) != len(b) { return }
	for i in 0 ..< len(a) {
		ea, eb := a[i], b[i]
		testing.expectf(t, ea.kind == eb.kind && ea.keyword == eb.keyword && ea.expected == eb.expected && ea.instance_location == eb.instance_location && ea.keyword_location == eb.keyword_location,
			"%s[%d] mismatch:\n  a=%v kw=%q exp=%q inst=%q kwloc=%q at=%d\n  b=%v kw=%q exp=%q inst=%q kwloc=%q at=%d",
			label, i, ea.kind, ea.keyword, ea.expected, ea.instance_location, ea.keyword_location, ea.at,
			eb.kind, eb.keyword, eb.expected, eb.instance_location, eb.keyword_location, eb.at, loc = loc)
		if compare_at {
			testing.expectf(t, ea.at == eb.at, "%s[%d] byte offset mismatch: %d vs %d", label, i, ea.at, eb.at, loc = loc)
		}
	}
}

// Clones a `check.Plan` with `.Factored` cleared from all records (rebasing `.first` pointers),
// so factored and unfactored runs can be compared entry by entry.
clone_unfactored_plan :: proc(src: ^check.Plan, allocator := context.allocator) -> check.Plan {
	out := src^
	out.records = slice.clone(src.records, allocator)
	out.solo = slice.clone(src.solo, allocator)
	base := uintptr(raw_data(src.records))
	for &r in out.records {
		r.flags -= {.Factored}
		if r.first != nil {
			idx := int(uintptr(r.first) - base) / size_of(src.records[0])
			r.first = &out.records[idx]
		}
	}
	for &s in out.solo {
		s.flags -= {.Factored}
		if s.first != nil {
			idx := int(uintptr(s.first) - base) / size_of(src.records[0])
			s.first = &out.records[idx]
		}
	}
	if len(out.records) > 1 {
		out.root = &out.records[1]
	}
	return out
}

destroy_cloned_plan :: proc(p: ^check.Plan, allocator := context.allocator) {
	delete(p.records, allocator)
	delete(p.solo, allocator)
}

// Compares a factored plan against an unfactored clone entry-for-entry across `inputs`.
expect_factored_parity :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	inputs: []string,
	opts := check.Options{},
	label := "",
	want_len := -1,
	want_inst := "",
	want_kw := "",
	want_kw_loc := "",
	want_expected := "",
	loc := #caller_location,
) {
	unfac := clone_unfactored_plan(plan)
	defer destroy_cloned_plan(&unfac)
	for input in inputs {
		s_fac, s_unfac: check.Sink
		check.sink_init(&s_fac)
		check.sink_init(&s_unfac)
		defer check.sink_destroy(&s_fac)
		defer check.sink_destroy(&s_unfac)
		rf := mock.check_text(input, plan, &mock.FMT, opts, &s_fac)
		ru := mock.check_text(input, &unfac, &mock.FMT, opts, &s_unfac)
		defer check.result_destroy(&rf)
		defer check.result_destroy(&ru)
		testing.expectf(t, rf.valid == ru.valid, "%s: valid mismatch %v vs %v", label if label != "" else input, rf.valid, ru.valid, loc = loc)
		expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], label if label != "" else input, compare_at = true, loc = loc)
		if want_len >= 0 {
			testing.expect_value(t, len(s_fac.entries), want_len, loc = loc)
		}
		if len(s_fac.entries) > 0 {
			e := s_fac.entries[0]
			if want_inst != "" { testing.expect_value(t, e.instance_location, want_inst, loc = loc) }
			if want_kw != "" { testing.expect_value(t, e.keyword, want_kw, loc = loc) }
			if want_kw_loc != "" { testing.expect_value(t, e.keyword_location, want_kw_loc, loc = loc) }
			if want_expected != "" { testing.expect_value(t, e.expected, want_expected, loc = loc) }
		}
	}
}

// Checks `input` streamed and built, verdict-only and with a sink, with and without `arm_errors`, and expects every run
// to agree with `want_valid`, the stream and document sinks to hold the same entries, and the entries without
// `arm_errors` to be among those with it, in order, and to hold each of those with it outside an arm of a choice.
expect_check :: proc(t: ^testing.T, plan: ^check.Plan, input: string, want_valid: bool, opts := check.Options{}, format: ^tape.Format = nil, check_doc := true, loc := #caller_location) {
	modes: [2]check.Sink
	defer for &s in modes { check.sink_destroy(&s) }
	for &s, i in modes {
		o := opts
		o.arm_errors = i == 1
		check.sink_init(&s)
		expect_check_mode(t, plan, input, want_valid, o, format, check_doc, &s, loc)
	}
	basic, detailed := modes[0].entries[:], modes[1].entries[:]
	j := 0
	for e in basic {
		for j < len(detailed) && !same_entry(e, detailed[j]) { j += 1 }
		if !testing.expectf(t, j < len(detailed), "%q: entry %v %q without arm_errors is not among those with it", input, e.kind, e.keyword_location, loc = loc) { return }
		j += 1
	}
	for e in detailed {
		if strings.contains(e.keyword_location, "/oneOf/") || strings.contains(e.keyword_location, "/anyOf/") { continue }
		found := false
		for b in basic { if same_entry(e, b) { found = true; break } }
		testing.expectf(t, found, "%q: entry %v %q outside a choice is missing without arm_errors", input, e.kind, e.keyword_location, loc = loc)
	}
}

expect_check_batch :: proc(t: ^testing.T, plan: ^check.Plan, ok_inputs, bad_inputs: []string, opts := check.Options{}, format: ^tape.Format = nil, check_doc := true, loc := #caller_location) {
	for s in ok_inputs { expect_check(t, plan, s, true, opts, format, check_doc, loc = loc) }
	for s in bad_inputs { expect_check(t, plan, s, false, opts, format, check_doc, loc = loc) }
}

@(private = "file")
same_entry :: proc(a, b: check.Check_Error) -> bool {
	return a.kind == b.kind && a.keyword == b.keyword && a.expected == b.expected && a.instance_location == b.instance_location && a.keyword_location == b.keyword_location
}

@(private = "file")
expect_check_mode :: proc(t: ^testing.T, plan: ^check.Plan, input: string, want_valid: bool, opts: check.Options, format: ^tape.Format, check_doc: bool, sink_stream: ^check.Sink, loc: runtime.Source_Code_Location) {
	r_verdict := mock.check_text(input, plan, format, opts)
	defer check.result_destroy(&r_verdict)
	testing.expectf(t, r_verdict.valid == want_valid, "stream verdict on %q: valid=%v (err=%v), want %v", input, r_verdict.valid, r_verdict.err.kind, want_valid, loc = loc)

	r_sink := mock.check_text(input, plan, format, opts, sink_stream)
	defer check.result_destroy(&r_sink)
	testing.expectf(t, r_sink.valid == want_valid, "stream sink on %q: valid=%v (entries=%d), want %v", input, r_sink.valid, len(sink_stream.entries), want_valid, loc = loc)
	if want_valid {
		testing.expect_value(t, len(sink_stream.entries), 0, loc = loc)
	} else if r_sink.err.walk_err == nil && r_sink.err.kind != .Exceeded {
		testing.expectf(t, len(sink_stream.entries) > 0, "expected sink entries on invalid %q", input, loc = loc)
	}

	if !check_doc || opts.dups == .Refuse || opts.budget != {} { return }
	doc, berr := mock.build_text(input, format, {dups = opts.dups})
	if !testing.expectf(t, berr == nil, "build of %q: %v", input, berr, loc = loc) { return }
	defer tape.destroy(&doc)
	r_doc := check.check_document(&doc, plan, opts)
	defer check.result_destroy(&r_doc)
	testing.expectf(t, r_doc.valid == want_valid, "doc verdict on %q: valid=%v, want %v", input, r_doc.valid, want_valid, loc = loc)

	sink_doc: check.Sink
	check.sink_init(&sink_doc)
	defer check.sink_destroy(&sink_doc)
	r_ds := check.check_document(&doc, plan, opts, &sink_doc)
	defer check.result_destroy(&r_ds)
	testing.expectf(t, r_ds.valid == want_valid, "doc sink on %q: valid=%v, want %v", input, r_ds.valid, want_valid, loc = loc)
	expect_entries_equal(t, sink_stream.entries[:], sink_doc.entries[:], input, loc = loc)
}

// `expect_check` over the markup-like `mock.GROUP_FMT`, whose repeated names read as one array.
expect_group :: proc(t: ^testing.T, plan: ^check.Plan, input: string, want_valid: bool, loc := #caller_location) {
	expect_check(t, plan, input, want_valid, format = &mock.GROUP_FMT, loc = loc)
}
