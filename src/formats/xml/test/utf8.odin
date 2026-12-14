package xml_tests

import "core:testing"
import "stury:testkit"
import "stury:formats/xml"

// Text, an attribute value, a name or a character reference with ill-formed UTF-8, or one of a code point XML does not
// allow, is refused by a read, or the text it makes is flagged `SPELLING_LAX`: no text node without the flag holds it.
@(test)
ill_formed_text_is_refused_or_flagged :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_utf8_refused_or_flagged(
		t, xml.reads(.Xml), xml.as(.Xml),
		{
			"<a>x\xFFy</a>", "<a>x\xC3(</a>", "<a b=\"x\xE2\x82\"/>", "<a><b>\xED\xA0\x80</b></a>", "<a\xFF/>", "<a b\xC0=\"1\"/>",
			"<a><![CDATA[x\xFFy]]></a>", "<a>&#xD800;</a>", "<a>&#x110000;</a>", "<a b=\"&#xDFFF;\"/>", "<a>&#0;</a>",
			"<a>\xF0\x9F\x98</a>", "<a>\xC0\xAF</a>",
		},
		.Refuse_Or_Flag, {.Invalid_Utf8, .Lone_Surrogate, .Unread_Entity},
	)
}
