package dsv_tests

import "core:testing"
import "stury:formats/dsv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:testkit"

// Validate, build, read cells by key and by place, scan paths, pass format options, and format errors.
@(test)
dsv_read_scan_and_error_message :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("name,qty\nbolt,12\n# note\n\"a,b\",3\n")
	opts := dsv.Options {
		format = tape.Dsv_Options{comment = '#'},
	}
	testing.expect_value(t, dsv.validate(src, .Csv, opts), nil)
	doc, err := dsv.build(src, .Csv, opts)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := tape.Reader{&doc, nil}
	buf: [16]u8
	n, _, _ := tape.length(r, tape.ROOT, context.allocator)
	testing.expect_value(t, n, 2)
	row, _ := tape.element(r, tape.ROOT, 1)
	cell, p := tape.member(r, row, "name")
	text, ok := tape.node_text(&doc, cell, buf[:])
	testing.expect(t, p == .Found && ok && text == "a,b")
	wrong, wp := tape.element(r, row, 1)
	testing.expect(t, wp == .Wrong_Kind && wrong == tape.NO_NODE)
	qty, _ := tape.member(r, row, "qty")
	qty_text, _ := tape.node_text(&doc, qty, buf[:])
	testing.expect_value(t, qty_text, "3")

	inferred := dsv.Options {
		format = tape.Dsv_Options{comment = '#', infer = true},
	}
	dq, dqerr := tape.demand_of({{tape.Index(0), tape.Name("qty")}})
	defer tape.destroy(&dq)
	sq, sqerr := dsv.scan(src, &dq, .Csv, {}, inferred)
	defer tape.destroy(&sq)
	qnode, qp, qhas := tape.answer({&sq, nil}, 0, 0)
	size, is_number := tape.node_number(&sq, qnode)
	testing.expect(t, dqerr == nil && sqerr == nil && qhas && qp == .Found && is_number && size == spell.Number{12, .Int})
	d, derr := tape.demand_of({{tape.Index(-1), tape.Name("name")}})
	defer tape.destroy(&d)
	s, serr := dsv.scan(src, &d, .Csv, {stop_early = true}, opts)
	defer tape.destroy(&s)
	last, lp, has := tape.answer({&s, nil}, 0, 0)
	stext, _ := tape.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && stext == "a,b")

	bad_src := transmute([]u8)string("a,b\n\"x,1\n")
	_, bad := dsv.build(bad_src)
	fault, faulted := bad.(tape.Fault)
	testing.expect(t, faulted && fault.kind == .Truncated && fault.at == 4)
	msg: [64]u8
	testing.expect_value(t, dsv.error_message(msg[:], bad, bad_src), "2:1: Unfinished quoted field")
	_, refused := dsv.build(bad_src, .Csv, {format = tape.Dsv_Options{delimiter = '"'}})
	option, is_option := refused.(tape.Bad_Option)
	testing.expect(t, is_option && option.option == "delimiter")
}
