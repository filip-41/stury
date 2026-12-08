package cbor_tests

import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:testkit"

// A text string, or a key, with ill-formed UTF-8 is refused by a strict read and flagged `SPELLING_LAX` under
// `.Invalid_Utf8`: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for hex in ([]string{"63 61 ff 62", "81 62 c3 28", "a1 62 e2 82 01", "a1 63 f0 9f 98 01", "63 ed a0 80", "7f 61 ff ff"}) {
		src := testkit.hex(hex)
		strict, err := cbor.build(src)
		testing.expectf(t, err != nil, "%s: a strict read took ill-formed text", hex)
		tape.destroy(&strict)
		doc, lax_err := cbor.build(src, opts = {tolerate = {.Invalid_Utf8}})
		testing.expect_value(t, lax_err, nil)
		testkit.expect_valid_text(t, &doc)
		tape.destroy(&doc)
	}
}
