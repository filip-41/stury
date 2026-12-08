package dsv_tests

import "core:testing"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:testkit"

// A cell or a header name with ill-formed UTF-8 is refused by a strict read and flagged `SPELLING_LAX` under
// `.Invalid_Utf8`: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string{
		"a,b\n1,x\xFFy\n", "a,b\n\"x\xC3(\",2\n", "a\xE2\x82,b\n1,2\n", "a,b\n1,\"p\"\"\xED\xA0\x80\"\n", "a,b\n\xF0\x9F\x98,2\n",
		"a\xFF\n", "a,b\n1,2\n3,\xC0\xAF\n", "a,b\n1,\"x\ny\xFF\"\n",
	}) {
		for spec in ([]dsv.Spec{.Csv, .Tsv}) {
			src := transmute([]u8)text
			testing.expectf(t, dsv.validate(src, spec) != nil, "%v %q: a strict validate took ill-formed text", spec, text)
			strict, err := dsv.build(src, spec)
			testing.expectf(t, err != nil, "%v %q: a strict read took ill-formed text", spec, text)
			testkit.expect_valid_text(t, &strict)
			tape.destroy(&strict)
			doc, _ := dsv.build(src, spec, opts = {tolerate = {.Invalid_Utf8}})
			testkit.expect_valid_text(t, &doc)
			tape.destroy(&doc)
		}
	}
}
