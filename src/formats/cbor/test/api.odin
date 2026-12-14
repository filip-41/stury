package cbor_tests

import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:testkit"

// A program that reads CBOR imports `cbor` alone: validate, build and read a document, find a value with no document,
// scan the values paths reach, read a tag and a bignum, take format options, and tell a fault from an answer.
@(test)
cbor_alone_serves_a_program :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// {"name": "stury", "tags": ["a", "b"], "size": 12, "when": 0("2013-03-21T20:04:00Z"), "big": 2(h'010000000000000000')}
	src := []u8 {
		0xa5, 0x64, 'n', 'a', 'm', 'e', 0x65, 's', 't', 'u', 'r', 'y',
		0x64, 't', 'a', 'g', 's', 0x82, 0x61, 'a', 0x61, 'b',
		0x64, 's', 'i', 'z', 'e', 0x0c,
		0x64, 'w', 'h', 'e', 'n', 0xc0, 0x74, '2', '0', '1', '3', '-', '0', '3', '-', '2', '1', 'T', '2', '0', ':', '0', '4', ':', '0', '0', 'Z',
		0x63, 'b', 'i', 'g', 0xc2, 0x49, 0x01, 0, 0, 0, 0, 0, 0, 0, 0,
	}
	testing.expect_value(t, cbor.validate(src), nil)
	doc, err := cbor.build(src)
	defer cbor.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := cbor.Reader{&doc, nil}
	at, p := cbor.member(r, cbor.ROOT, "name")
	buf: [32]u8
	name, ok := cbor.node_text(&doc, at, buf[:])
	testing.expect(t, p == .Found && ok && name == "stury")
	tags, _ := cbor.member(r, cbor.ROOT, "tags")
	n, _, _ := cbor.length(r, tags, context.allocator)
	testing.expect_value(t, n, 2)

	when_at, _ := cbor.member(r, cbor.ROOT, "when")
	big_at, _ := cbor.member(r, cbor.ROOT, "big")
	tag_numbers: [2]u64
	for f in doc.facts {
		number, is_number := cbor.fact_number(&doc, f)
		testing.expect(t, is_number && f.kind == .Tag_Number)
		tag_numbers[0 if f.node == when_at else 1] = number.bits
	}
	testing.expect_value(t, len(doc.facts), 2)
	testing.expect_value(t, tag_numbers, [2]u64{0, 2})
	digits, digits_ok := cbor.node_text(&doc, big_at, buf[:])
	testing.expect(t, digits_ok && digits == "18446744073709551616")

	a, ferr := cbor.find(src, []cbor.Step{cbor.Name("size")})
	size, is_number := cbor.node_number(cbor.as(.Cbor), src, cbor.answer_node(a))
	testing.expect(t, ferr == nil && a.outcome == .Found && is_number && size == cbor.Number{12, .Int})
	d, derr := cbor.demand_of({{cbor.Name("tags"), cbor.Index(-1)}})
	defer cbor.destroy(&d)
	s, serr := cbor.scan(src, &d)
	defer cbor.destroy(&s)
	last, lp, has := cbor.answer({&s, nil}, 0, 0)
	text, _ := cbor.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && text == "b")

	// A fault past a line feed byte is placed by its offset, not by a line and column.
	bad_src := []u8{0x82, 0x0a, 0x01, 0x02}
	_, bad := cbor.build(bad_src)
	fault, faulted := bad.(cbor.Fault)
	testing.expect(t, faulted && fault.kind == .Bad_Char && fault.at == 3)
	msg: [64]u8
	testing.expect_value(t, cbor.error_message(msg[:], bad, bad_src), "byte 3: Bytes after the item")
	_, other := cbor.build(bad_src, .Cbor, {format = tape.Dsv_Options{}})
	testing.expect_value(t, other, cbor.Error(cbor.Bad_Option{"format"}))
	_, refused := cbor.find(src, []cbor.Step{cbor.Name("size")}, .Cbor, {}, {dups = .Refuse})
	option, is_option := refused.(cbor.Bad_Option)
	testing.expect(t, is_option && option.option == "dups")
}
