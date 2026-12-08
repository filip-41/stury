package json_tests

import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:testkit"

// A string or key with ill-formed UTF-8, or an escape of a lone surrogate half, is refused by a strict read and
// flagged `SPELLING_LAX` under its tolerance: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string{"[\"a\xFFb\"]", "{\"k\xC3(\":1}", "[\"\xE2\x82\"]", "[\"\xED\xA0\x80\"]", `["\ud800"]`, `{"\udc00x":1}`, `["a\\\ud83dz"]`}) {
		src := transmute([]u8)text
		testing.expectf(t, json.validate(src) != nil, "%q: a strict validate took ill-formed text", text)
		strict, err := json.build(src)
		testing.expectf(t, err != nil, "%q: a strict read took ill-formed text", text)
		tape.destroy(&strict)
		doc, lax_err := json.build(src, opts = {tolerate = {.Invalid_Utf8, .Lone_Surrogate}})
		testing.expect_value(t, lax_err, nil)
		testkit.expect_valid_text(t, &doc)
		tape.destroy(&doc)
	}
}
