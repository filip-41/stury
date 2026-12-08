package check_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:testkit/mock"

// ---------------------------------------------------------------------------
// Expectations
// ---------------------------------------------------------------------------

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
