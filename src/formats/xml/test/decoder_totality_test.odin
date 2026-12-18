package xml_tests

import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lib/core/tape"
import "stury:testkit"

// A scalar node built directly over arbitrary bytes (as a wire document could hold) must decode without reading past
// its span: unclosed references, constructs, CDATA sections and malformed markup simply fail to decode.
@(test)
xml_decoders_are_total_on_untrusted_spans :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	decode_span :: proc(src: string, spelling: u16) -> (out: string, ok: bool) {
		raw := transmute([]u8)src
		doc := tape.Document{
			src    = raw,
			nodes  = []tape.Node{{lo = 0, n = u32(len(raw)), kind = .String, role = .Value, spelling = spelling}},
			format = xml.as(.Xml),
		}
		buf := make([]u8, max(len(raw) * 2, 64), context.temp_allocator)
		return tape.node_text(&doc, tape.Node_Index(0), buf)
	}
	Content_Case :: struct {
		src:  string,
		want: string,
		ok:   bool,
	}
	content := [?]Content_Case{
		{"&", "", false},
		{"&#", "", false},
		{"&#x", "", false},
		{"&name", "", false},
		{"&#123", "", false},
		{"&#x1", "", false},
		{"<![CDATA[unclosed", "", false},
		{"<![CDATA[x]]", "", false},
		{"<", "", false},
		{"<!--unclosed", "", false},
		{"<?unclosed", "", false},
		{"<notmarkup>", "", false},
		{"&amp;&#65;&#x42;", "&AB", true},
		{"<![CDATA[<x>]]>", "<x>", true},
		{"a<!--c-->b<?p d?>c", "abc", true},
		{"&#999999999999999999999999999999999999;", "\uFFFD", true},
		{"&#x100000000000000000000;", "\uFFFD", true},
		{"&#x110000;", "\uFFFD", true},
		{"&#xD800;", "\uFFFD", true},
		{"&#;", "", false},
		{"&#x;", "", false},
		{"&#z;", "", false},
		{"&#12a;", "", false},
		{"&#x1g;", "", false},
		{"&#99999999999999999999z;", "", false},
	}
	for c in content {
		got, ok := decode_span(c.src, tape.SPELLING_DECODE)
		testing.expectf(t, ok == c.ok && got == c.want, "content %q: got (%q, %v), want (%q, %v)", c.src, got, ok, c.want, c.ok)
	}

	attr_spelling := tape.SPELLING_DECODE | u16(1 << 14) // `SPELLING_ATTRIBUTE`
	for s in ([?]string{"&", "&#", "&#x", "&name", "&#123", "a &amp; &#9; b"}) {
		got, ok := decode_span(s, attr_spelling)
		if strings.contains(s, "&amp;") {
			testing.expectf(t, ok && got == "a & \t b", "attr %q: got (%q, %v)", s, got, ok)
		} else {
			testing.expectf(t, !ok && got == "", "attr %q: got (%q, %v), want failure", s, got, ok)
		}
	}
}

// A DTD entity whose replacement span lies outside the DTD or source bytes decodes as empty rather than slicing out of
// bounds; this can only arise from corrupted/untrusted format data.
@(test)
xml_entity_text_rejects_out_of_range_spans :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`<!DOCTYPE r [<!ENTITY e "x">]><r>&e;</r>`)
	doc, err := xml.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	rd := tape.Reader{doc = &doc}
	text_node, presence := tape.member(rd, tape.ROOT, "r")
	testing.expect_value(t, presence, tape.Presence.Found)

	m, is_markup := &doc.ext.format.(tape.Markup_Ext)
	testing.expect(t, is_markup)
	if !is_markup || len(m.dtd.entities) == 0 {
		return
	}
	decode_r :: proc(doc: ^tape.Document, r: tape.Node_Index) -> (string, bool) {
		buf := make([]u8, 64, context.temp_allocator)
		return tape.node_text(doc, r, buf)
	}
	got, ok := decode_r(&doc, text_node)
	testing.expectf(t, ok && got == "x", "baseline decode: (%q, %v)", got, ok)

	e := &m.dtd.entities[0]
	// Stored replacement text out of range: both offset and length, and zero length at a bad offset.
	e.text_lo, e.text_n = u64(len(m.dtd.bytes)) + 16, 1
	got, ok = decode_r(&doc, text_node)
	testing.expectf(t, ok && got == "", "stored lo out of range: (%q, %v)", got, ok)

	e.text_lo, e.text_n = 0, u32(len(m.dtd.bytes)) + 16
	got, ok = decode_r(&doc, text_node)
	testing.expectf(t, ok && got == "", "stored n out of range: (%q, %v)", got, ok)

	e.text_lo, e.text_n = u64(len(m.dtd.bytes)) + 16, 0
	got, ok = decode_r(&doc, text_node)
	testing.expectf(t, ok && got == "", "stored empty span past end: (%q, %v)", got, ok)

	// Non-stored replacement text in source bytes out of range.
	e.flags -= {.Stored}
	e.text_lo, e.text_n = u64(len(doc.src)) + 16, 1
	got, ok = decode_r(&doc, text_node)
	testing.expectf(t, ok && got == "", "source lo out of range: (%q, %v)", got, ok)
	e.text_lo, e.text_n = 0, u32(len(doc.src)) + 16
	got, ok = decode_r(&doc, text_node)
	testing.expectf(t, ok && got == "", "source n out of range: (%q, %v)", got, ok)
}

// DTD entity expansion encoding out-of-range or surrogate numeric refs (which encode to 3-byte U+FFFD)
// must check the actual encoded byte length against `buf` rather than `utf8.rune_size` (which returns -1).
@(test)
xml_dtd_expand_checks_encoded_rune_room_on_tight_buffer :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`<!DOCTYPE r [<!ENTITY e "x">]><r>&e;</r>`)
	doc, err := xml.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)

	dtd_spelling := tape.SPELLING_DECODE | u16(1 << 12) // `SPELLING_DTD`
	for bad_ref in ([?]string{"a&#x110000;", "a&#xD800;"}) {
		raw := transmute([]u8)bad_ref
		untrusted := tape.Document{
			src    = raw,
			nodes  = []tape.Node{{lo = 0, n = u32(len(raw)), kind = .String, role = .Value, spelling = dtd_spelling}},
			ext    = doc.ext,
			format = xml.as(.Xml),
		}
		// Buffer sizes 0..3 are too small for "a" (1 byte) + "\uFFFD" (3 bytes); must fail without writing OOB.
		sentinel: [8]u8
		for sz in 0 ..< 4 {
			for &b in sentinel {
				b = 0xA5
			}
			got, ok := tape.node_text(&untrusted, tape.Node_Index(0), sentinel[:sz])
			testing.expectf(t, !ok && got == "", "%q with buf[:%d]: got (%q, %v), want failure", bad_ref, sz, got, ok)
			for i in sz ..< len(sentinel) {
				testing.expectf(t, sentinel[i] == 0xA5, "%q with buf[:%d]: OOB write at sentinel[%d]=0x%02x", bad_ref, sz, i, sentinel[i])
			}
		}
		// Exact 4-byte buffer succeeds.
		got, ok := tape.node_text(&untrusted, tape.Node_Index(0), sentinel[:4])
		testing.expectf(t, ok && got == "a\uFFFD", "%q with buf[:4]: got (%q, %v)", bad_ref, got, ok)
	}

	// Malformed numeric refs under DTD expansion must fail cleanly.
	for bad_ref in ([?]string{"&#;", "&#x;", "&#12a;", "&#z;", "&#x1g;"}) {
		raw := transmute([]u8)bad_ref
		untrusted := tape.Document{
			src    = raw,
			nodes  = []tape.Node{{lo = 0, n = u32(len(raw)), kind = .String, role = .Value, spelling = dtd_spelling}},
			ext    = doc.ext,
			format = xml.as(.Xml),
		}
		buf: [16]u8
		got, ok := tape.node_text(&untrusted, tape.Node_Index(0), buf[:])
		testing.expectf(t, !ok && got == "", "dtd %q: got (%q, %v), want failure", bad_ref, got, ok)
	}
}
