package html_tests

import "core:testing"
import "stury:formats/html"
import "stury:testkit"

// Text, an attribute value, a name or a character reference with ill-formed UTF-8 is read as U+FFFD and flagged
// `SPELLING_LAX`: no text node without the flag holds it.
@(test)
ill_formed_text_is_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_utf8_refused_or_flagged(
		t, html.reads(.Html), html.as(.Html),
		{
			"<p>x\xFFy</p>", "<p>x\xC3(</p>", "<p b=\"x\xE2\x82\">t</p>", "<p b='\xED\xA0\x80'>t</p>", "<p\xFF>t</p>", "<p b\xC0=1>t</p>",
			"<p b=x\xFFy>t</p>", "<p>&#xD800;</p>", "<p>&#x110000;</p>", "<p b=\"&#xDFFF;\">t</p>", "<p>&#0;</p>", "<p>\xF0\x9F\x98</p>",
			"<!-- \xFF --><p>t</p>", "<script>x\xFF</script>", "<textarea>x\xFF</textarea>", "<title>x\xC0\xAF</title>", "x\xFF<p>y</p>",
			"<p>a\x00b</p>",
		},
		.Flag_Only, check_validate = false,
	)
}
