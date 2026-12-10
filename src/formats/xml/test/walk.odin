// The tokens a walk passes and the faults it returns, for small texts.
package xml_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/base/encoding"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/xml"

@(test)
a_text_only_element_is_its_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, hi, err := tokens_of("<a>hi</a>")
	testing.expect_value(t, err, nil)
	testing.expect_value(t, hi, 9)
	testing.expect_value(t, got, "Object Key:a String:hi End")
}

@(test)
an_empty_element_is_null :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of("<a/>")
	testing.expect_value(t, got, "Object Key:a Null End")
	got, _, _ = tokens_of("<a></a>")
	testing.expect_value(t, got, "Object Key:a Null End")
}

@(test)
attributes_are_facts_after_the_key :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of(`<a x="1" y='2'>t</a>`)
	testing.expect_value(t, got, `Object Key:a Attribute:x="1" Attribute:y='2' String:t End`)
}

@(test)
an_element_with_children_is_an_object :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of("<r><a>1</a><b/></r>")
	testing.expect_value(t, got, "Object Key:r Object:<r> Key:a String:1 Key:b Null End:</r> End")
}

@(test)
text_between_children_is_a_text_member :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of("<r>x<a/>y</r>")
	testing.expect_value(t, got, "Object Key:r Object:<r> Key String:x Key:a Null Key String:y End:</r> End")
}

@(test)
whitespace_between_children_is_not_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of("<r>\n  <a/>\n  <b/>\n</r>")
	testing.expect_value(t, got, "Object Key:r Object:<r> Key:a Null Key:b Null End:</r> End")
}

@(test)
references_and_cdata_mark_the_run_for_decoding :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of("<a>x&amp;y</a>")
	testing.expect_value(t, got, "Object Key:a String*:x&amp;y End")
	got, _, _ = tokens_of("<a><![CDATA[<b>]]></a>")
	testing.expect_value(t, got, "Object Key:a String*:<![CDATA[<b>]]> End")
	got, _, _ = tokens_of("<a>x\r\ny</a>")
	testing.expect_value(t, got, "Object Key:a String*:x\r\ny End")
}

@(test)
comments_follow_the_position_rule :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of("<!--p--><r><!--a--><x/> <!--i-->\n<!--n--><y/>\n<!--f--></r><!--e-->")
	testing.expect_value(
		t,
		got,
		"Object Comment:<!--p--> Key:r Object:<r> Comment:<!--a--> Key:x Null Inline:<!--i--> Comment:<!--n--> Key:y Null Foot:<!--f--> End:</r> Inline:<!--e--> End",
	)
}

// A comment before an element's first child is the child's, one in an element with no child element is the element's
// foot, and the prolog's comments are the document's up to the last blank line and the root element's past it.
@(test)
comments_belong_to_the_first_child_and_the_empty_element :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of("<!--a-->\n\n<!--b-->\n<r><!--c--><x>1</x><e><!--z--></e><t>v<!--w--></t></r>")
	testing.expect_value(
		t,
		got,
		"Comment:<!--a--> Object Comment:<!--b--> Key:r Object:<r> Comment:<!--c--> Key:x String:1 Key:e Foot:<!--z--> Null:<!--z--> Key:t Foot:<!--w--> String*:v<!--w--> End:</r> End",
	)
}

@(test)
the_declaration_instructions_and_the_doctype_stand_before_the_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, _ := tokens_of(`<?xml version="1.0"?><?pi data?><!DOCTYPE r SYSTEM "r.dtd"><r/>`)
	testing.expect_value(t, got, "Directive:<?xml version=\"1.0\"?> Instruction:<?pi data?> Doctype:<!DOCTYPE r SYSTEM \"r.dtd\"> Object Key:r Null End")
}

// A hook skips a container, not a key, so the skip is answered at the object of the member it names.
@(test)
a_skip_hides_the_value_and_its_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	got, _, err := tokens_of("<r><a><b>1</b></a><c>2</c></r>", skip = "a")
	testing.expect_value(t, err, nil)
	testing.expect_value(t, got, "Object Key:r Object:<r> Key:a Object:<a> End:</a> Key:c String:2 End:</r> End")
}

@(test)
a_stop_ends_the_walk_with_no_fault :: proc(t: ^testing.T) {
	testkit.deadline(t)
	_, _, err := tokens_of("<r><a>1</a>", stop = 3)
	testing.expect_value(t, err, nil)
}

@(test)
well_formed_texts_are_accepted :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string {
			"<a/>",
			"\xef\xbb\xbf<a/>",
			"<a b='1'/>",
			"<a>&#65;&#x42;&lt;&gt;&amp;&apos;&quot;</a>",
			"<a>é中\U0001F600</a>",
			"<élément à=\"x\"/>",
			"<a b = \"1\" c='2' />",
			"<?xml version='1.0' encoding='UTF-8' standalone='yes'?>\n<a/>\n<!-- c -->\n<?p?>\n",
			"<a><!-- - --></a>",
			"<a>]</a>",
			"<a>]]</a>",
			"<a><![CDATA[]]]></a>",
			"<!DOCTYPE a PUBLIC \"-//X//Y\" \"y.dtd\"><a/>",
		}) {
		testing.expect_value(t, refusal(text), "")
	}
}

@(test)
ill_formed_texts_are_refused_at_their_byte :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		text:  string,
		fault: string,
	}
	for c in ([]Case {
			{"", "truncated@0"},
			{"   ", "truncated@3"},
			{"<a>", "truncated@3"},
			{"<a", "truncated@2"},
			{"<a></b>", "mismatched_tag@5"},
			{"<a></ab>", "mismatched_tag@6"},
			{"<a/><b/>", "junk_after_root@4"},
			{"<a/>x", "junk_after_root@4"},
			{"x<a/>", "prolog@0"},
			{"<a b='1' b='2'/>", "duplicate_attribute@9"},
			{"<a b=1/>", "quote@5"},
			{"<a b/>", "equals@4"},
			{"<a b='<'/>", "attribute_lt@6"},
			{"<a>]]></a>", "cdata_end@3"},
			{"<a>&nbsp;</a>", "undeclared_entity@3"},
			{"<a>&#0;</a>", "char_reference@3"},
			{"<a>&#xD800;</a>", "char_reference@3"},
			{"<a>& </a>", "reference@3"},
			{"<a>\x01</a>", "control_char@3"},
			{"<a>\xff</a>", "invalid_utf8@3"},
			{"<a>\xef\xbf\xbe</a>", "non_char@3"},
			{"<a><!-- -- --></a>", "comment_dashes@8"},
			{"<a><!-- a ---></a>", "comment_dashes@10"},
			{"<a><?xml x?></a>", "reserved_target@5"},
			{"<a><?1 x?></a>", "instruction@5"},
			{"<?xml version='2.0'?><a/>", "declaration@5"},
			{"<?xml version='1.0' encoding='shift_jis'?><a/>", "encoding@19"},
			{"<a/><?xml version='1.0'?>", "reserved_target@6"},
			{"<a x='1'y='2'/>", "space@8"},
			{"<1/>", "name@1"},
			{"<a><!x></a>", "markup@3"},
		}) {
		testing.expect_value(t, refusal(c.text), c.fault)
	}
}

@(test)
nesting_past_the_limit_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := strings.repeat("<a>", 5, context.temp_allocator)
	err := xml.validate(transmute([]u8)text, .Xml, {budget = {depth = 4}})
	e, bad := err.(tape.Exceeded)
	testing.expect_value(t, bad, true)
	testing.expect_value(t, e.kind, tape.Budget_Kind.Depth)
}

@(test)
a_declared_prefix_is_accepted_wherever_its_scope_reaches :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string {
			`<p:a xmlns:p="u"/>`,
			`<a xmlns:p="u"><p:b p:c="1"/></a>`,
			`<p:a p:b="1" xmlns:p="u"/>`,
			`<a xmlns:p="u"><b xmlns:p="v"><p:c/></b><p:d/></a>`,
			`<a xmlns="u"><b xmlns=""><c/></b></a>`,
			`<xml:a xml:lang="en"/>`,
			`<a xmlns:xml="http://www.w3.org/XML/1998/namespace"/>`,
			`<a xmlns:p="u" xmlns:q="u" p:x="1" y="2"/>`,
			`<a xmlns:p="u" xmlns:q="v" p:x="1" q:x="2"/>`,
			`<r><a xmlns:p="u&#32;v"><p:b/></a><a xmlns:p="w"><p:b/></a></r>`,
		}) {
		testing.expect_value(t, refusal(text), "")
	}
}

@(test)
a_prefix_with_no_declaration_in_scope_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, refusal(`<p:a/>`), "unbound_prefix@0")
	testing.expect_value(t, refusal(`<a p:b="1"/>`), "unbound_prefix@0")
	testing.expect_value(t, refusal(`<a><b xmlns:p="u"/><p:c/></a>`), "unbound_prefix@19")
	testing.expect_value(t, refusal(`<a xmlns:p="u"><b xmlns:p="v"/><p:c p:d="1" q:e="2"/></a>`), "unbound_prefix@31")
}

@(test)
a_name_that_is_no_qualified_name_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string{`<:a/>`, `<a:/>`, `<a:b:c xmlns:a="u"/>`, `<a:1 xmlns:a="u"/>`, `<a xmlns:p="u" p:/>`, `<a xmlns:p:q="u"/>`, `<a xmlns:="u"/>`}) {
		testing.expect(t, refusal(text) != "", text)
	}
	testing.expect_value(t, refusal(`<?a:b c?><a/>`), "qualified_name@2")
}

@(test)
the_reserved_prefixes_and_uris_are_kept :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, refusal(`<a xmlns:xmlns="u"/>`), "reserved_prefix@3")
	testing.expect_value(t, refusal(`<a xmlns:xml="u"/>`), "reserved_prefix@3")
	testing.expect_value(t, refusal(`<xmlns:a/>`), "reserved_prefix@0")
	testing.expect_value(t, refusal(`<a xmlns:p="http://www.w3.org/XML/1998/namespace"/>`), "reserved_namespace@3")
	testing.expect_value(t, refusal(`<a xmlns="http://www.w3.org/2000/xmlns/"/>`), "reserved_namespace@3")
	testing.expect_value(t, refusal(`<a xmlns:p=""/>`), "empty_binding@3")
}

@(test)
two_attributes_of_one_expanded_name_are_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, refusal(`<a xmlns:p="u" xmlns:q="u" p:x="1" q:x="2"/>`), "duplicate_expanded@0")
	testing.expect_value(t, refusal(`<a xmlns:p="u" p:x="1" p:x="2"/>`), "duplicate_attribute@23")
	testing.expect_value(t, refusal(`<a xmlns:p="u v" xmlns:q="u&#32;v"><b p:x="1" q:x="2"/></a>`), "duplicate_expanded@35")
	testing.expect_value(t, refusal(`<a xmlns:p="u v" xmlns:q="u&#9;v"><b p:x="1" q:x="2"/></a>`), "")
	tokenized := `<!DOCTYPE a [<!ATTLIST a xmlns:q NMTOKEN #IMPLIED>]><a xmlns:p="u" xmlns:q=" u "><b p:x="1" q:x="2"/></a>`
	testing.expect_value(t, refusal(tokenized), "duplicate_expanded@81")
}

@(test)
a_fault_is_found_at_every_offset_across_blocks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	pads := [?]string{"a", "é", "中", "\U0001F600", " ", "&amp;", "\n"}
	for pad in pads {
		for n in 0 ..< 200 {
			body := strings.repeat(pad, n, context.temp_allocator)
			whole := fmt.tprintf("<r>%s</r>", body)
			testing.expect_value(t, refusal(whole), "")
			whole = fmt.tprintf("<r a='%s'>%s</r>", body, body)
			testing.expect_value(t, refusal(whole), "")
			bad := fmt.tprintf("<r>%s\x01</r>", body)
			testing.expect_value(t, refusal(bad), fmt.tprintf("control_char@%d", 3 + n * len(pad)))
			bad = fmt.tprintf("<r a='%s<'/>", body)
			testing.expect_value(t, refusal(bad), fmt.tprintf("attribute_lt@%d", 6 + n * len(pad)))
			bad = fmt.tprintf("<r>%s\xff</r>", body)
			testing.expect_value(t, refusal(bad), fmt.tprintf("invalid_utf8@%d", 3 + n * len(pad)))
		}
	}
}

@(test)
a_truncated_multibyte_rune_is_refused_at_its_head :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for n in 0 ..< 130 {
		body := strings.repeat("a", n, context.temp_allocator)
		for tail in ([]string{"\xe4\xb8", "\xf0\x9f\x98", "\xc3"}) {
			text := fmt.tprintf("<r>%s%s</r>", body, tail)
			testing.expect_value(t, refusal(text), fmt.tprintf("invalid_utf8@%d", 3 + n))
		}
	}
}

@(test)
many_attributes_are_checked_for_repeats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for count in ([]int{15, 16, 17, 40, 300}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "<r")
		for i in 0 ..< count {
			fmt.sbprintf(&b, " n%d='v'", i)
		}
		plain := fmt.tprintf("%s/>", strings.to_string(b))
		testing.expect_value(t, refusal(plain), "")
		for again in ([]int{0, count / 2, count - 1}) {
			twice := fmt.tprintf("%s n%d='w'/>", strings.to_string(b), again)
			got := refusal(twice)
			testing.expectf(t, strings.has_prefix(got, "duplicate_attribute@"), "%d attributes, repeat of %d: %s", count, again, got)
		}
	}
}

@(test)
deep_nesting_grows_the_frame_stack :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for depth in ([]int{2, 63, 64, 65, 1000, 1024, 1025, 20000}) {
		b := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< depth {
			strings.write_string(&b, "<a x='1'>")
		}
		strings.write_string(&b, "t")
		for _ in 0 ..< depth {
			strings.write_string(&b, "</a>")
		}
		src := transmute([]u8)strings.to_string(b)
		testing.expect_value(t, xml.validate(src, .Xml, {budget = {depth = u32(depth)}}), nil)
		testing.expect(t, xml.validate(src, .Xml, {budget = {depth = u32(depth - 1)}}) != nil)
	}
}

@(test)
a_name_of_the_fifth_edition_is_accepted :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string{"<\U00010000z/>", "<a\xdb\xa9/>", "<a\xef\xbb\xbf/>", "<a\xc2\xb7/>", "<_/>"}) {
		testing.expect_value(t, refusal(text), "")
	}
	for text in ([]string{"<\xc2\xb7a/>", "<-a/>", "<.a/>", "<\xcc\x80a/>"}) {
		testing.expect_value(t, refusal(text), "name@1")
	}
	testing.expect_value(t, refusal("<a\xc3\x97/>"), "space@2")
	testing.expect_value(t, refusal("<:a/>"), "qualified_name@0")
}

@(test)
ascii_compatible_encoding_declarations :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Pure-ASCII inputs declaring ASCII-compatible single-byte encodings are accepted without `transcoded`.
	for text in ([]string {
			`<?xml version="1.0" encoding="ISO-8859-1"?><a k="1">hi</a>`,
			`<?xml version='1.0' encoding='iso-8859-1'?><a/>`,
			`<?xml version="1.0" encoding="US-ASCII"?><a/>`,
			`<?xml version="1.0" encoding="us-ascii"?><a>&#xe9;</a>`,
		}) {
		testing.expect_value(t, refusal(text), "")
		doc, ok := built(t, text)
		testing.expect(t, ok)
		if ok {
			_, found := testkit.member_at(&doc, {"a"})
			testing.expect(t, found)
		}
	}

	// Untranscoded inputs declaring UTF-16/UTF-32 (even pure ASCII), or non-ASCII bytes under single-byte encodings,
	// or a conflicting UTF-8 BOM, fail cleanly with `.Encoding`.
	for text in ([]string {
			`<?xml version="1.0" encoding="UTF-16"?><a/>`,
			`<?xml version="1.0" encoding="UTF-16"?><a>café</a>`,
			`<?xml version="1.0" encoding="UTF-16LE"?><a/>`,
			`<?xml version="1.0" encoding="UTF-16BE"?><a/>`,
			`<?xml version="1.0" encoding="UTF-32"?><a/>`,
			`<?xml version="1.0" encoding="UTF-32LE"?><a/>`,
			`<?xml version="1.0" encoding="UTF-32BE"?><a/>`,
			`<?xml version="1.0" encoding="ISO-8859-1"?><a>café</a>`,
			`<?xml version="1.0" encoding="latin1"?><a>café</a>`,
			`<?xml version="1.0" encoding="windows-1252"?><a>€10</a>`,
			"<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><a>\xe9</a>",
			"<?xml version=\"1.0\" encoding=\"windows-1252\"?><a>\x80</a>",
			"\xef\xbb\xbf<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><a/>",
			"<?xml version=\"1.0\" encoding=\"US-ASCII\"?><a>é</a>",
		}) {
		got := refusal(text)
		testing.expectf(t, strings.has_prefix(got, "encoding@"), "%q -> %q, want encoding@...", text, got)
	}

	// When `Xml_Options{transcoded = true}` is set, valid UTF-8 with recognized non-UTF-8 encoding declarations succeeds.
	transcoded_opts := xml.Options{format = xml.Xml_Options{transcoded = true}}
	for text in ([]string {
			`<?xml version="1.0" encoding="ISO-8859-1"?><a>café</a>`,
			`<?xml version="1.0" encoding="latin1"?><a>café</a>`,
			`<?xml version="1.0" encoding="windows-1252"?><a>€10</a>`,
			`<?xml version="1.0" encoding="UTF-16"?><a>café</a>`,
			`<?xml version="1.0" encoding="UTF-32LE"?><a>café</a>`,
		}) {
		testing.expect_value(t, xml.validate(transmute([]u8)text, .Xml, transcoded_opts), nil)
		doc, ok := built(t, text, transcoded_opts)
		testing.expect(t, ok)
		if ok {
			_, found := testkit.member_at(&doc, {"a"})
			testing.expect(t, found)
		}
	}

	// End-to-end detect + transcode -> XML build for raw ISO-8859-1 and windows-1252 inputs,
	// while ASCII XML declaring UTF-16/UTF-32 is never mis-detected for single-byte transcoding.
	{
		raw := "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><r>caf\xe9</r>"
		enc, ok := xml.declared_encoding(transmute([]u8)raw)
		testing.expect(t, ok && enc == .Latin1)
		u8_src, _, owned, terr := encoding.transcode_to_utf8(transmute([]u8)raw, enc)
		defer if owned { delete(u8_src) }
		testing.expect_value(t, terr.kind, encoding.Error_Kind.None)
		doc, berr := xml.build(u8_src, .Xml, transcoded_opts)
		defer xml.destroy(&doc)
		testing.expect_value(t, berr, nil)
		s, _ := testkit.text_at(&doc, "r")
		testing.expect_value(t, s, "café")

		for ascii_mb in ([?]string{
			`<?xml version="1.0" encoding="UTF-16"?><r>hi</r>`,
			`<?xml version="1.0" encoding="UTF-32LE"?><r>hi</r>`,
			`<?xml version="1.0" encoding="UTF-8"?><r>hi</r>`,
		}) {
			_, mb_ok := xml.declared_encoding(transmute([]u8)ascii_mb)
			testing.expectf(t, !mb_ok, "expected declared_encoding(%q) == false", ascii_mb)
		}
	}

	// Streaming pieces reject raw untranscoded bytes in a later chunk under `ISO-8859-1` with `.Encoding`,
	// while accepting valid transcoded UTF-8 even when split across chunks.
	{
		chunk1 := `<?xml version="1.0" encoding="ISO-8859-1"?><a>`
		chunk2 := "ok\xe9</a>"
		full := strings.concatenate({chunk1, chunk2}, context.temp_allocator)
		p := tape.Pieces{}
		defer tape.destroy(&p)
		err1 := xml.validate(transmute([]u8)full[:len(chunk1)], .Xml, {pieces = &p})
		testing.expect_value(t, err1, nil)
		testing.expect(t, p.more)
		p.last = true
		p.from = p.keep
		err2 := xml.validate(transmute([]u8)full[p.from:], .Xml, {pieces = &p})
		testing.expect_value(t, testkit.code_of(err2), "encoding")
	}
	{
		full := `<?xml version="1.0" encoding="ISO-8859-1"?><a>café</a>`
		split := len(`<?xml version="1.0" encoding="ISO-8859-1"?><a>caf`) + 1 // mid-UTF-8 rune
		p := tape.Pieces{}
		defer tape.destroy(&p)
		opts := xml.Options{pieces = &p, format = xml.Xml_Options{transcoded = true}}
		testing.expect_value(t, xml.validate(transmute([]u8)full[:split], .Xml, opts), nil)
		p.last = true
		p.from = p.keep
		testing.expect_value(t, xml.validate(transmute([]u8)full[p.from:], .Xml, opts), nil)
	}
}

@(test)
xml_11_char_and_restricted_char_rules :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Under XML 1.1, character references U+0001..=U+001F and U+007F..=U+009F are accepted (including in DTD entities).
	for text in ([]string {
			`<?xml version="1.1"?><a>&#x1;</a>`,
			`<?xml version="1.1"?><a>&#1;&#x1f;&#x7f;&#x85;&#x9f;</a>`,
			`<?xml version="1.1"?><a k="&#x1;"/>`,
			`<?xml version="1.1"?><!DOCTYPE a [<!ENTITY ctl "&#x1;">]><a>&ctl;</a>`,
			"<?xml version=\"1.1\"?><a>\xc2\x85</a>", // literal U+0085 (NEL) is NOT a RestrictedChar
		}) {
		testing.expectf(t, refusal(text) == "", "xml 1.1 accept %q -> %q", text, refusal(text))
	}
	// Verify decoded value of `&#x1;` under XML 1.1.
	{
		doc, ok := built(t, `<?xml version="1.1"?><a>&#x1;</a>`)
		testing.expect(t, ok)
		if ok {
			s, _ := testkit.text_at(&doc, "a")
			testing.expect_value(t, s, "\x01")
		}
	}

	// Under XML 1.1, `&#x0;`, surrogates, noncharacters, and literal RestrictedChar (`0x1..=0x8`, `0xB..=0xC`,
	// `0xE..=0x1F`, `0x7F..=0x84`, `0x86..=0x9F`) are rejected.
	for bad in ([]string {
			`<?xml version="1.1"?><a>&#x0;</a>`,
			`<?xml version="1.1"?><a>&#0;</a>`,
			`<?xml version="1.1"?><a>&#xd800;</a>`,
			`<?xml version="1.1"?><a>&#xfffe;</a>`,
			`<?xml version="1.1"?><a>&#x110000;</a>`,
			"<?xml version=\"1.1\"?><a>\x01</a>",
			"<?xml version=\"1.1\"?><a>\x7f</a>",
			"<?xml version=\"1.1\"?><a k=\"\x7f\"/>",
			"<?xml version=\"1.1\"?><a>\xc2\x80</a>",
			"<?xml version=\"1.1\"?><a>\xc2\x84</a>",
			"<?xml version=\"1.1\"?><a>\xc2\x86</a>",
			"<?xml version=\"1.1\"?><a>\xc2\x9f</a>",
			// XML 1.0 still rejects `&#x1;`
			`<?xml version="1.0"?><a>&#x1;</a>`,
		}) {
		testing.expectf(t, refusal(bad) != "", "expected refusal for %q", bad)
	}
}

@(test)
truncated_xml_declaration_pseudo_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string {
			`<?xml version="1.0" encoding="UTF-8`,
			`<?xml version="1.0" encoding=`,
			`<?xml version="1.0" encoding`,
			`<?xml version="1.0" standalone="yes`,
			`<?xml version="1.0" standalone=`,
			`<?xml version="1.0" standalone`,
		}) {
		err := xml.validate(transmute([]u8)text)
		f, is_f := err.(xml.Fault)
		testing.expectf(t, is_f && f.kind == .Truncated, "%q -> %v, want Truncated", text, err)
	}
}
