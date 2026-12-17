package json_tests

import "core:testing"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:testkit"

// Build and read a JSON document, scan the values paths reach, and format faults and option errors.
@(test)
json_read_scan_and_error_message :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`{"name": "stury", "tags": ["a", "b"], "size": 12}`)
	doc, err := json.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := tape.Reader{&doc, nil}
	at, p := tape.member(r, tape.ROOT, "name")
	buf: [16]u8
	name, ok := tape.node_text(&doc, at, buf[:])
	testing.expect(t, p == .Found && ok && name == "stury")
	tags, _ := tape.member(r, tape.ROOT, "tags")
	n, _, _ := tape.length(r, tags, context.allocator)
	testing.expect_value(t, n, 2)
	size_at, sp := tape.member(r, tape.ROOT, "size")
	size, is_number := tape.node_number(&doc, size_at)
	testing.expect(t, sp == .Found && is_number && size == spell.Number{12, .Int})
	d, derr := tape.demand_of({{tape.Name("tags"), tape.Index(-1)}})
	defer tape.destroy(&d)
	s, serr := json.scan(src, &d)
	defer tape.destroy(&s)
	last, lp, has := tape.answer({&s, nil}, 0, 0)
	text, _ := tape.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && text == "b")
	_, bad := json.build(transmute([]u8)string(`[1,]`))
	fault, faulted := bad.(tape.Fault)
	testing.expect(t, faulted && fault.kind == .Bad_Char && fault.at == 3)
	msg: [64]u8
	testing.expect_value(t, json.error_message(msg[:], bad, transmute([]u8)string(`[1,]`)), "1:4: Trailing comma before the closing bracket")
	_, refused := json.scan(src, &d, .Json, {}, {dups = .All})
	option, is_option := refused.(tape.Bad_Option)
	testing.expect(t, is_option && option.option == "dups")
	testing.expect_value(t, json.error_message(msg[:], refused, src), "Option not taken: dups")
}
