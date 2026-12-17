package dsv_tests

import "core:strings"
import "core:testing"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
records_scan_deduplicates_duplicate_headers_matching_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	cases := [?]struct {
		src: string,
		tol: tape.Tolerances,
	}{
		{"a,b,a\n1,2,3\n4,5,6\n", {}},
		{"a,b,a\n1,2\n4,5,6,7\n", {.Ragged}},
		{"a,b,a,a\n1,2,3,4\n5,6,7\n8,9\n", {.Ragged}},
		{"a,b,\"a\"\n1,2,3\n", {}},
	}

	dem, derr := tape.demand_of({{}})
	testing.expect(t, derr == nil)
	defer tape.destroy_demand(&dem)

	for tc in cases {
		raw := transmute([]u8)tc.src
		for pol in ([2]tape.Duplicates{.First, .Last}) {
			bdoc, berr := dsv.build(raw, .Csv, {dups = pol, tolerate = tc.tol})
			testing.expectf(t, berr == nil, "build failed for %q (%v): %v", tc.src, pol, berr)
			defer tape.destroy(&bdoc)

			r := dsv.records_open(raw, .Lines, .Csv, {dups = pol, tolerate = tc.tol})
			defer tape.destroy_records(&r)

			out: [8]tape.Record
			docs: [8]tape.Document
			n := dsv.records_scan(&r, &dem, out[:], docs[:])
			testing.expect_value(t, r.err, tape.Error(nil))

			sb := strings.builder_make(context.temp_allocator)
			strings.write_byte(&sb, '[')
			for i in 0 ..< n {
				testing.expect_value(t, out[i].err, tape.Error(nil))
				if i > 0 { strings.write_byte(&sb, ',') }
				strings.write_string(&sb, render(&docs[i]))
			}
			strings.write_byte(&sb, ']')
			testing.expectf(t, strings.to_string(sb) == render(&bdoc),
				"records_scan vs build mismatch for %q (%v): scan=%s build=%s",
				tc.src, pol, strings.to_string(sb), render(&bdoc))
		}
	}
}
