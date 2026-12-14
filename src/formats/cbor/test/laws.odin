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
	a: testkit.Agreement
	defer delete(a.shapes)
	rows := [?]string {
		"a201020304", "a26161016162820203", "826161a161626163", "a56161614161626142616361436164614461656145",
		"5f42010243030405ff", "7f657374726561646d696e67ff", "9fff", "9f018202039f0405ffff", "9f01820203820405ff",
		"83018202039f0405ff", "83019f0203ff820405", "bf61610161629f0203ffff", "826161bf61626163ff", "bf6346756ef563416d7421ff",
	}
	for r in rows {
		src := testkit.hex(r)
		held := make([]u8, len(src))
		defer delete(held)
		copy(held, src)
		testkit.readers_agree(t, cbor.reads(.Cbor), cbor.as(.Cbor), held, {}, r, &a)
	}
	testing.expect_value(t, a.texts, len(rows))
}

@(test)
records_at_a_path_agree_with_the_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	specs := cbor_specs()
	testkit.binary_expect_records_at_generated(t, specs[:], 0xcb1, random_item)
}
