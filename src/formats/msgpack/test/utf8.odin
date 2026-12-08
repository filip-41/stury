package msgpack_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// A str, or a key, with ill-formed UTF-8 is refused by a strict read and flagged `SPELLING_LAX` under
// `.Invalid_Utf8`: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for hex in ([]string{"a3 61 ff 62", "91 a2 c3 28", "81 a3 e2 82 01 01", "81 a4 f0 9f 98 01 01", "a3 ed a0 80", "d9 03 ff fe fd"}) {
		src := testkit.hex(hex)
		strict, err := msgpack.build(src)
		testing.expectf(t, err != nil, "%s: a strict read took ill-formed text", hex)
		tape.destroy(&strict)
		doc, lax_err := msgpack.build(src, opts = {tolerate = {.Invalid_Utf8}})
		testing.expect_value(t, lax_err, nil)
		testkit.expect_valid_text(t, &doc)
		tape.destroy(&doc)
	}
}
