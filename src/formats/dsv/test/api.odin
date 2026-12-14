package dsv_tests

import "core:testing"
import "stury:formats/dsv"
import "stury:testkit"

// A program that reads delimited text imports `dsv` alone: validate, build and read cells by key and by place,
// find a cell with no document, scan the cells paths reach, take format options, and tell a fault from an answer.
@(test)
dsv_alone_serves_a_program :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("name,qty\nbolt,12\n# note\n\"a,b\",3\n")
	opts := dsv.Options {
		format = dsv.Dsv_Options{comment = '#'},
	}
	testing.expect_value(t, dsv.validate(src, .Csv, opts), nil)
	doc, err := dsv.build(src, .Csv, opts)
	defer dsv.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := dsv.Reader{&doc, nil}
	buf: [16]u8
	n, _, _ := dsv.length(r, dsv.ROOT, context.allocator)
	testing.expect_value(t, n, 2)
	row, _ := dsv.element(r, dsv.ROOT, 1)
	cell, p := dsv.member(r, row, "name")
	text, ok := dsv.node_text(&doc, cell, buf[:])
	testing.expect(t, p == .Found && ok && text == "a,b")
	wrong, wp := dsv.element(r, row, 1)
	testing.expect(t, wp == .Wrong_Kind && wrong == dsv.NO_NODE)
	qty, _ := dsv.member(r, row, "qty")
	qty_text, _ := dsv.node_text(&doc, qty, buf[:])
	testing.expect_value(t, qty_text, "3")

	inferred := dsv.Options {
		format = dsv.Dsv_Options{comment = '#', infer = true},
	}
	a, ferr := dsv.find(src, []dsv.Step{dsv.Index(0), dsv.Name("qty")}, .Csv, {}, inferred)
	size, is_number := dsv.node_number(dsv.as(.Csv), src, dsv.answer_node(a))
	testing.expect(t, ferr == nil && a.outcome == .Found && is_number && size == dsv.Number{12, .Int})
	d, derr := dsv.demand_of({{dsv.Index(-1), dsv.Name("name")}})
	defer dsv.destroy(&d)
	s, serr := dsv.scan(src, &d, .Csv, {stop_early = true}, opts)
	defer dsv.destroy(&s)
	last, lp, has := dsv.answer({&s, nil}, 0, 0)
	stext, _ := dsv.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && stext == "a,b")

	bad_src := transmute([]u8)string("a,b\n\"x,1\n")
	_, bad := dsv.build(bad_src)
	fault, faulted := bad.(dsv.Fault)
	testing.expect(t, faulted && fault.kind == .Truncated && fault.at == 4)
	msg: [64]u8
	testing.expect_value(t, dsv.error_message(msg[:], bad, bad_src), "2:1: Unfinished quoted field")
	_, refused := dsv.build(bad_src, .Csv, {format = dsv.Dsv_Options{delimiter = '"'}})
	option, is_option := refused.(dsv.Bad_Option)
	testing.expect(t, is_option && option.option == "delimiter")
}
