package cbor_tests

import "core:testing"
import "stury:formats/cbor"
import "stury:testkit"

// A text string, or a key, with ill-formed UTF-8 is refused by a strict read and flagged `SPELLING_LAX` under
// `.Invalid_Utf8`: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	testkit.expect_utf8_refused_or_flagged(
		t, cbor.reads(.Cbor), cbor.as(.Cbor),
		{"63 61 ff 62", "81 62 c3 28", "a1 62 e2 82 01", "a1 63 f0 9f 98 01", "63 ed a0 80", "7f 61 ff ff"},
		.Refuse_And_Tolerate, {.Invalid_Utf8}, is_hex = true,
	)
}
