package toml_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/toml"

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

@(test)
invalid_utf8_tolerance_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	valid := transmute([]u8)string("a = 1\n")
	lax := toml.Options{tolerate = {.Invalid_Utf8}}
	steps := [?]tape.Step{tape.Name("a")}
	paths := [?][]tape.Step{steps[:]}
	dem, derr := tape.demand_of(paths[:])
	testing.expect_value(t, derr, nil)
	defer tape.destroy_demand(&dem)

	for spec in toml.Spec {
		testing.expect_value(t, toml.validate(valid, spec, lax), tape.Error(tape.Bad_Option{"tolerate"}))
		doc, berr := toml.build(valid, spec, lax)
		testing.expect_value(t, berr, tape.Error(tape.Bad_Option{"tolerate"}))
		tape.destroy(&doc)
		_, ferr := toml.find(valid, steps[:], spec, {}, lax)
		testing.expect_value(t, ferr, tape.Error(tape.Bad_Option{"tolerate"}))
		sdoc, serr := toml.scan(valid, &dem, spec, {}, lax)
		testing.expect_value(t, serr, tape.Error(tape.Bad_Option{"tolerate"}))
		tape.destroy(&sdoc)
	}
}
