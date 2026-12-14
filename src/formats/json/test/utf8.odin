package json_tests

import "core:testing"
import "stury:formats/json"
import "stury:testkit"

// A string or key with ill-formed UTF-8, or an escape of a lone surrogate half, is refused by a strict read and
// flagged `SPELLING_LAX` under its tolerance: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_utf8_refused_or_flagged(
		t, json.reads(.Json), json.as(.Json),
		{"[\"a\xFFb\"]", "{\"k\xC3(\":1}", "[\"\xE2\x82\"]", "[\"\xED\xA0\x80\"]", `["\ud800"]`, `{"\udc00x":1}`, `["a\\\ud83dz"]`},
		.Refuse_And_Tolerate, {.Invalid_Utf8, .Lone_Surrogate},
	)
}
