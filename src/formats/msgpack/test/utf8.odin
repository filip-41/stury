package msgpack_tests

import "core:testing"
import "stury:formats/msgpack"
import "stury:testkit"

// A str, or a key, with ill-formed UTF-8 is refused by a strict read and flagged `SPELLING_LAX` under
// `.Invalid_Utf8`: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_utf8_refused_or_flagged(
		t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack),
		{"a3 61 ff 62", "91 a2 c3 28", "81 a3 e2 82 01 01", "81 a4 f0 9f 98 01 01", "a3 ed a0 80", "d9 03 ff fe fd"},
		.Refuse_And_Tolerate, {.Invalid_Utf8}, is_hex = true, check_validate = false,
	)
}
