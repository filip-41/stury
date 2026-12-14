package yaml_tests

import "core:testing"
import "stury:testkit"
import "stury:formats/yaml"

// A scalar or key with ill-formed UTF-8, or an escape of a surrogate half or of a code point past U+10FFFF, is refused
// by a read, which takes no tolerance for it: no text node without `SPELLING_LAX` holds it.
@(test)
ill_formed_text_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_utf8_refused_or_flagged(
		t, yaml.reads(.Yaml_1_2), yaml.as(.Yaml_1_2),
		{
			"a: x\xFFy\n", "x\xFFy: 1\n", "a: \"x\xC3(\"\n", "a: 'x\xE2\x82'\n", "- \xED\xA0\x80\n", "a: |\n  x\xFFy\n",
			"a: >\n  x\xF0\x9F\x98\n", "{a: x\xFF}\n", "a: \"\\ud800\"\n", "a: \"\\U00110000\"\n", "\"\\udc00\": 1\n", "? \xC0\xAF\n: 1\n",
		},
		.Refuse_Or_Flag,
	)
}
