package html_deep

import "core:testing"
import "stury:lib/core/tape"
import "stury:formats/html"
import "stury:testkit"

@(private = "file")
read_nested :: proc(read: int, text: []u8) -> bool {
	if read <= testkit.DEEP_CORE_READS {
		return testkit.deep_read_markup_nested(read, html.reads(.Fragment), html.as(.Fragment), text, "div")
	}
	doc, err := html.build(text, .Fragment, {budget = {depth = 200_000}})
	defer tape.destroy(&doc)
	if err != nil {
		return false
	}
	out, _, werr := html.write(&doc, .Fragment)
	defer delete(out)
	return werr == nil && len(out) == len(text)
}

// A thread with 1 MiB stack reads and writes 100,000 nested `<div>` elements cleanly with zero stack overflow.
@(test)
reads_nest_100000_levels_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_reads_on_thread(t, 1 << 20, testkit.DEEP_CORE_READS + 2, testkit.deep_nested_wrapped(100_000, "<div>", "1", "</div>"), "html_elements", read_nested)
	free_all(context.temp_allocator)
}
