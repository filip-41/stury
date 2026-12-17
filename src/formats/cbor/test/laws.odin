package cbor_tests

import "core:testing"
import "stury:formats/cbor"
import "stury:testkit"

// The read laws of `testkit` over random items of every kind and their mutations.

@(test)
reads_agree_on_generated_items :: proc(t: ^testing.T) {
	testkit.deadline(t)
	specs := cbor_specs()
	testkit.binary_expect_reads_agree_generated(t, specs[:], 0xcb0, random_item, {texts = 60, refused = 60, scans = 20_000, on_path = 20_000, shapes = 30})
}

// The readers law over the tables of Appendix A, each row's item alone.
@(test)
reads_agree_on_the_appendix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	a: testkit.Agreement
	defer delete(a.shapes)
	for r in APPENDIX_A_CONTAINERS {
		testkit.readers_agree(t, cbor.reads(.Cbor), cbor.as(.Cbor), testkit.hex(r), {}, r, &a)
	}
	testing.expect_value(t, a.texts, len(APPENDIX_A_CONTAINERS))
}

@(test)
records_at_a_path_agree_with_the_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	specs := cbor_specs()
	testkit.binary_expect_records_at_generated(t, specs[:], 0xcb1, random_item)
}
