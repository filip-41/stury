package msgpack_tests

import "core:testing"
import "stury:formats/msgpack"
import "stury:lib/core/tape"
import "stury:testkit"

// Standalone caller smoke test importing `stury:formats/msgpack` alone: validate, build, find, scan,
// timestamp/ext facts, format options, and fault reporting.
@(test)
msgpack_alone_serves_a_program :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// {"name": "stury", "tags": ["a", "b"], "size": 12, "when": ts(1363896240), "raw": ext(42, 0xdeadbeef)}
	src := []u8 {
		0x85,
		0xa4, 'n', 'a', 'm', 'e', 0xa5, 's', 't', 'u', 'r', 'y',
		0xa4, 't', 'a', 'g', 's', 0x92, 0xa1, 'a', 0xa1, 'b',
		0xa4, 's', 'i', 'z', 'e', 0x0c,
		0xa4, 'w', 'h', 'e', 'n', 0xd6, 0xff, 0x51, 0x4b, 0x67, 0xb0,
		0xa3, 'r', 'a', 'w', 0xd6, 42, 0xde, 0xad, 0xbe, 0xef,
	}
	testing.expect_value(t, msgpack.validate(src), nil)
	doc, err := msgpack.build(src)
	defer msgpack.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := msgpack.Reader{&doc, nil}
	at, p := msgpack.member(r, msgpack.ROOT, "name")
	buf: [48]u8
	name, ok := msgpack.node_text(&doc, at, buf[:])
	testing.expect(t, p == .Found && ok && name == "stury")

	tags, _ := msgpack.member(r, msgpack.ROOT, "tags")
	n, _, _ := msgpack.length(r, tags, context.allocator)
	testing.expect_value(t, n, 2)

	when_at, _ := msgpack.member(r, msgpack.ROOT, "when")
	raw_at, _ := msgpack.member(r, msgpack.ROOT, "raw")
	ts_text, ts_ok := msgpack.node_text(&doc, when_at, buf[:])
	testing.expectf(t, ts_ok && ts_text == "2013-03-21T20:04:00Z", "when = %q (%v)", ts_text, ts_ok)
	testing.expect(t, .Dates in doc.flags && msgpack.date_kind(&doc, when_at) == .Datetime && msgpack.date_kind(&doc, raw_at) == .None)
	testing.expect(t, .Tag in doc.present && .Tag_Number in doc.present)
	testing.expect_value(t, len(msgpack.facts_of(&doc, when_at)), 1)
	raw_bytes := msgpack.span_bytes(&doc, doc.nodes[raw_at].lo, doc.nodes[raw_at].n)
	testing.expect_value(t, string(raw_bytes), "\xde\xad\xbe\xef")

	testing.expect_value(t, len(doc.facts), 2)
	tag_vals: [2]i64
	for f in doc.facts {
		num, is_num := msgpack.fact_number(&doc, f)
		testing.expect(t, is_num && f.kind == .Tag_Number)
		tag_vals[0 if f.node == when_at else 1] = i64(num.bits)
	}
	testing.expect_value(t, tag_vals, [2]i64{-1, 42})

	a, ferr := msgpack.find(src, []msgpack.Step{msgpack.Name("size")})
	size, is_number := msgpack.node_number(msgpack.as(.Msgpack), src, msgpack.answer_node(a))
	testing.expect(t, ferr == nil && a.outcome == .Found && is_number && size == msgpack.Number{12, .Int})

	d, derr := msgpack.demand_of({{msgpack.Name("tags"), msgpack.Index(-1)}})
	defer msgpack.destroy(&d)
	s, serr := msgpack.scan(src, &d)
	defer msgpack.destroy(&s)
	last, lp, has := msgpack.answer({&s, nil}, 0, 0)
	text, _ := msgpack.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && text == "b")

	bad_src := []u8{0x92, 0x0a, 0x01, 0x02}
	_, bad := msgpack.build(bad_src)
	fault, faulted := bad.(msgpack.Fault)
	testing.expect(t, faulted && fault.kind == .Bad_Char && fault.at == 3)
	msg: [64]u8
	testing.expect_value(t, msgpack.error_message(msg[:], bad, bad_src), "byte 3: Trailing bytes after the item")
	_, other := msgpack.build(bad_src, .Msgpack, {format = tape.Dsv_Options{}})
	testing.expect_value(t, other, msgpack.Error(msgpack.Bad_Option{"format"}))
	_, refused := msgpack.find(src, []msgpack.Step{msgpack.Name("size")}, .Msgpack, {}, {dups = .Refuse})
	option, is_option := refused.(msgpack.Bad_Option)
	testing.expect(t, is_option && option.option == "dups")
}
