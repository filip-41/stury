package yaml_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/yaml"

// A scalar or key with ill-formed UTF-8, or an escape of a surrogate half or of a code point past U+10FFFF, is refused
// by a read, which takes no tolerance for it: no text node without `SPELLING_LAX` holds it.
@(test)
ill_formed_text_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string{
		"a: x\xFFy\n", "x\xFFy: 1\n", "a: \"x\xC3(\"\n", "a: 'x\xE2\x82'\n", "- \xED\xA0\x80\n", "a: |\n  x\xFFy\n",
		"a: >\n  x\xF0\x9F\x98\n", "{a: x\xFF}\n", "a: \"\\ud800\"\n", "a: \"\\U00110000\"\n", "\"\\udc00\": 1\n", "? \xC0\xAF\n: 1\n",
	}) {
		src := transmute([]u8)text
		doc, err := yaml.build(src)
		testing.expectf(t, err != nil, "%q: a read took ill-formed text", text)
		testkit.expect_valid_text(t, &doc)
		tape.destroy(&doc)
		testing.expectf(t, yaml.validate(src) != nil, "%q: validate took ill-formed text", text)
	}
}
