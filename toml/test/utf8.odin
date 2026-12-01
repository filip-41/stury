package toml_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:toml"

// A string or key with ill-formed UTF-8, or an escape of a surrogate half or of a code point past U+10FFFF, is refused
// by a strict read and flagged `SPELLING_LAX` under `.Invalid_Utf8`: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string{
		"a = \"x\xFFy\"\n", "a = 'x\xC3('\n", "\"k\xE2\x82\" = 1\n", "a = \"\"\"x\xF0\x9F\x98\"\"\"\n", "a = '''x\xFF'''\n",
		"[\"t\xFF\"]\nb = 1\n", "a = { \"k\xFF\" = 1 }\n", "a = \"\\ud800\"\n", "a = \"\\U00110000\"\n", "a = [\"\xED\xA0\x80\"]\n",
		"a = \"x\xC0\xAF\"\n",
	}) {
		src := transmute([]u8)text
		testing.expectf(t, toml.validate(src) != nil, "%q: a strict validate took ill-formed text", text)
		strict, err := toml.build(src)
		testing.expectf(t, err != nil, "%q: a strict read took ill-formed text", text)
		testkit.expect_valid_text(t, &strict)
		tape.destroy(&strict)
		doc, _ := toml.build(src, opts = {tolerate = {.Invalid_Utf8, .Lone_Surrogate}})
		testkit.expect_valid_text(t, &doc)
		tape.destroy(&doc)
	}
}
