package xml_deep

import "core:testing"
import "stury:formats/xml"
import "stury:testkit"

@(private = "file")
read_nested :: proc(read: int, text: []u8) -> bool {
	return testkit.deep_read_markup_nested(read, xml.reads(.Xml), xml.as(.Xml), text, "a")
}

// A thread of one MiB reads a text of 100,000 levels, which the levels past the frame take from the allocator and not
// from the stack.
@(test)
reads_nest_100000_levels_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_reads_on_thread(t, 1 << 20, testkit.DEEP_CORE_READS + 1, testkit.deep_nested_wrapped(100_000, "<a>", "1", "</a>"), "elements", read_nested)
	free_all(context.temp_allocator)
}
