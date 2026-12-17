package toml_tests

import "core:testing"
import "stury:testkit"
import "stury:lib/core/tape"
import "stury:formats/toml"

// A program that reads TOML imports `toml` alone: build and read a document, scan the values paths reach, and tell a
// fault from an answer.
@(test)
toml_alone_serves_a_program :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("name = \"stury\"\ntags = [\"a\", \"b\"]\n[tbl]\nsize = 12\n")
	doc, err := toml.build(src)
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
	d, derr := tape.demand_of({{tape.Name("tags"), tape.Index(-1)}})
	defer tape.destroy(&d)
	s, serr := toml.scan(src, &d)
	defer tape.destroy(&s)
	last, lp, has := tape.answer({&s, nil}, 0, 0)
	text, _ := tape.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && text == "b")
	bad := transmute([]u8)string("a = 1\na = 2\n")
	_, berr := toml.build(bad)
	fault, faulted := berr.(tape.Fault)
	testing.expect(t, faulted && fault.at == 6)
	msg: [64]u8
	testing.expect_value(t, toml.error_message(msg[:], berr, bad), "2:1: Key defined twice")
	_, refused := toml.scan(src, &d, .Toml_1_0, {}, {dups = .All})
	option, is_option := refused.(tape.Bad_Option)
	testing.expect(t, is_option && option.option == "dups")
}
