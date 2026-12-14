package msgpack_tests

import "core:testing"
import "stury:testkit"

// The read and record laws of `testkit` across random MessagePack items, specs, and mutations.

@(test)
reads_agree_on_generated_items :: proc(t: ^testing.T) {
	testkit.deadline(t)
	specs := msgpack_specs()
	testkit.binary_expect_reads_agree_generated(t, specs[:], 0x99a0, random_item, {texts = 60, refused = 60, scans = 10_000, on_path = 10_000, shapes = 20})
}

@(test)
records_at_a_path_agree_with_the_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	specs := msgpack_specs()
	testkit.binary_expect_records_at_generated(t, specs[:], 0x99a1, random_item)
}
